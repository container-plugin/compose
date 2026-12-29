import CommandProcess
import Darwin
import Foundation
import Testing

private final class ComposeTestBundle: NSObject {}

func startUnrelatedFixtureProcess() throws -> ProcessGroup {
  let command = Process()
  command.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
  command.arguments = [
    "-e", "select undef, undef, undef, 1 while getppid() == $ARGV[0]",
    String(ProcessInfo.processInfo.processIdentifier),
  ]
  return try ProcessGroup(command, output: .nullDevice, errors: .nullDevice)
}

let fixturePipeWriter = #"""
  write_fixture_pipe() {
    /usr/bin/perl -MFcntl=O_RDWR,O_NONBLOCK,O_NOFOLLOW -e '
      my ($path, $line) = @ARGV;
      sysopen my $pipe, $path, O_RDWR | O_NONBLOCK | O_NOFOLLOW or exit 0;
      exit 0 unless -p $pipe;
      my $message = "$line\n";
      syswrite($pipe, $message) == length($message) or die "write $path: $!";
    ' -- "$1" "$2"
  }
  """#

func checkAbandonedFixtureGate(in directory: URL, gate: String, command: [String]) throws {
  let path = directory.appendingPathComponent(gate)
  try #require(mkfifo(path.path, 0o600) == 0)
  let child = Process()
  child.executableURL = directory.appendingPathComponent("container")
  child.arguments = command
  child.standardInput = FileHandle.nullDevice
  child.standardOutput = FileHandle.nullDevice
  child.standardError = FileHandle.nullDevice
  let finished = DispatchSemaphore(value: 0)
  child.terminationHandler = { _ in finished.signal() }
  try child.run()
  defer {
    if child.isRunning { kill(child.processIdentifier, SIGKILL) }
    child.waitUntilExit()
  }
  try #require(finished.wait(timeout: .now() + 5) == .success)
  #expect(child.terminationReason == .exit && child.terminationStatus == 0)
}

func closeFixturePipe(_ url: URL) {
  let fd = open(url.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
  guard fd >= 0 else { return }
  defer { close(fd) }
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { return }
  let pipe = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
  try? pipe.write(contentsOf: Data("teardown\n".utf8))
}

func composeExecutable() throws -> URL {
  let bundle = Bundle(for: ComposeTestBundle.self).bundleURL
  let products = bundle.deletingLastPathComponent()
  let executable = products.appendingPathComponent("compose")
  try #require(
    FileManager.default.isExecutableFile(atPath: executable.path)
      && (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
    "swift test must build the compose product alongside its test bundle: \(products.path)")
  return executable
}
