import Darwin
import Dispatch
import Foundation
import Testing

@testable import ComposeKit

struct NativeLogFollowTests {
  @Test func followsAnInitiallyStoppedIndexedReplicaWithoutReplayingHistory() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    let replica = "logfixture-app-2"
    try fixture.inventory([
      fixture.record("logfixture-app-1", index: 1),
      fixture.record(replica, index: 2),
      fixture.record("logfixture-app-run", index: 2, oneOff: true),
    ])
    try fixture.write("discarded history\nretained history\n", to: replica)
    let child = try fixture.launch(["--index", "2", "--tail", "1", "app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { fixture.output == "retained history\n" })
    try #require(child.isRunning)

    try fixture.write("discarded startup\nretained startup\n", to: replica)
    try fixture.inventory([
      fixture.record("logfixture-app-1", index: 1),
      fixture.record(replica, index: 2, running: true, restarted: true),
    ])
    try #require(fixture.wait { fixture.output == "retained history\nretained startup\n" })
    try fixture.write("live output\n", to: "live")
    try #require(fixture.wait { fixture.output.hasSuffix("live output\n") })

    try fixture.inventory([
      fixture.record("logfixture-app-1", index: 1),
      fixture.record(replica, index: 2, restarted: true),
    ])
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus == 0)
    #expect(fixture.output == "retained history\nretained startup\nlive output\n")
    try fixture.checkFollowerExited()
  }

  @Test func waitsForRemovalAndIgnoresOneOffsAndEmptySelections() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    try fixture.write("history\n", to: "logfixture-app-1")
    let oneOff = fixture.record("logfixture-app-run", oneOff: true)
    try fixture.inventory([fixture.record("logfixture-app-1"), oneOff])
    let child = try fixture.launch(["app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { fixture.output == "history\n" })
    try #require(child.isRunning)

    try fixture.inventory([oneOff])
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus == 0)
    #expect(fixture.output == "history\n")
    let empty = try fixture.launch(["app"])
    defer { fixture.stop(empty) }
    try #require(fixture.wait { !empty.isRunning })
    #expect(empty.terminationStatus == 0)
    #expect(fixture.output.isEmpty)
  }

  @Test func replaysAnExitedNativeReplacementOnceEvenWithTheSameStartDate() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    let id = "logfixture-app-1"
    try fixture.write("old start\n", to: id)
    try fixture.inventory([fixture.record(id)])
    let child = try fixture.launch(["app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { fixture.output == "old start\n" })
    try #require(child.isRunning)

    try fixture.write("replacement start\n", to: id)
    try fixture.inventory([fixture.record(id, replacement: true)])
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus == 0)
    #expect(fixture.output == "old start\nreplacement start\n")
  }

  @Test func waitsForANativeReplacementThatHasNeverStarted() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    let id = "logfixture-app-1"
    try fixture.write("old start\n", to: id)
    try fixture.inventory([fixture.record(id)])
    let child = try fixture.launch(["app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { fixture.output == "old start\n" })

    try fixture.write("stale output\n", to: id)
    try fixture.inventory([fixture.record(id, replacement: true, hasStarted: false)])
    try #require(fixture.wait { fixture.read("seen-inventory") == fixture.read("inventory") })
    try fixture.inventory([])
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus == 0)
    #expect(fixture.output == "old start\n")
  }

  @Test(arguments: [false, true])
  func handsOffARunningNativeFollowerToAReplacement(_ interrupt: Bool) throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    let id = "logfixture-app-1"
    try fixture.write("old workload\n", to: id)
    try fixture.inventory([fixture.record(id, running: true)])
    let child = try fixture.launch(["app"])
    defer { fixture.stop(child) }
    let original = try fixture.followerPIDs()
    try #require(fixture.wait { fixture.output == "old workload\n" })

    try fixture.write("replacement workload\n", to: id)
    try fixture.inventory([fixture.record(id, running: true, restarted: true, replacement: true)])
    try #require(fixture.wait { fixture.output == "old workload\nreplacement workload\n" })
    try #require(
      fixture.wait { fixture.read("pids") != original.map(String.init).joined(separator: " ") })
    let replacement = try fixture.followerPIDs()
    fixture.checkFollowerExited(original)
    try fixture.write("replacement live output\n", to: "live")
    try #require(fixture.wait { fixture.output.hasSuffix("replacement live output\n") })

    if interrupt {
      try #require(kill(child.processIdentifier, SIGINT) == 0)
    } else {
      try fixture.inventory([fixture.record(id, restarted: true, replacement: true)])
    }
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == (interrupt ? 128 + SIGINT : 0))
    #expect(fixture.output == "old workload\nreplacement workload\nreplacement live output\n")
    fixture.checkFollowerExited(replacement)
  }

  @Test(arguments: [SIGINT, SIGTERM])
  func interruptReleasesTheNativeFollowerTree(_ number: Int32) throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    try fixture.write("history\n", to: "logfixture-app-1")
    try fixture.inventory([fixture.record("logfixture-app-1")])
    let child = try fixture.launch(["app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { fixture.output == "history\n" })
    try fixture.write("startup\n", to: "logfixture-app-1")
    try fixture.inventory([fixture.record("logfixture-app-1", running: true, restarted: true)])
    try #require(fixture.wait { fixture.read("pids").split(separator: " ").count == 3 })
    try #require(kill(child.processIdentifier, number) == 0)
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 128 + number)
    try fixture.checkFollowerExited()
  }

  @Test func nativeFollowerFailureReleasesItsHelpersAndKeepsTheExitStatus() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    try fixture.write("native output\n", to: "logfixture-app-1")
    try fixture.inventory([fixture.record("logfixture-app-1", running: true)])
    try fixture.write("", to: "fail")
    let child = try fixture.launch(["app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus == 93)
    #expect(fixture.output == "native output\n")
    try fixture.checkFollowerExited()
  }

  @Test func followsANativeStartWhileAManagedPeerIsStreaming() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    let native = fixture.record("logfixture-app-1")
    let peer = fixture.record("logfixture-peer-1", service: "peer", running: true)
    let supervisor = try fixture.manage(peer, output: "managed one\n")
    defer { close(supervisor) }
    try fixture.write("native history\n", to: "logfixture-app-1")
    try fixture.inventory([native, peer])
    let child = try fixture.launch()
    defer { fixture.stop(child) }
    try #require(
      fixture.wait {
        fixture.output.contains("native history\n") && fixture.output.contains("managed one\n")
      })

    try fixture.write("native startup\n", to: "logfixture-app-1")
    try fixture.inventory([
      fixture.record("logfixture-app-1", running: true, restarted: true), peer,
    ])
    try #require(fixture.wait { fixture.output.contains("native startup\n") })
    try fixture.appendManaged(peer, "managed two\n")
    try #require(fixture.wait { fixture.output.contains("managed two\n") })

    try fixture.inventory([peer])
    try fixture.checkFollowerExited()
    #expect(child.isRunning)
    try #require(flock(supervisor, LOCK_UN) == 0)
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus == 0)
    #expect(fixture.output.components(separatedBy: "native history\n").count == 2)
  }

  @Test func retainsTheNativeTimestampDiagnostic() throws {
    let fixture = try NativeLogFixture()
    defer { fixture.remove() }
    try fixture.inventory([fixture.record("logfixture-app-1")])
    let child = try fixture.launch(["--since", "1m", "app"])
    defer { fixture.stop(child) }
    try #require(fixture.wait { !child.isRunning })
    #expect(child.terminationStatus != 0)
    #expect(fixture.output.isEmpty)
    #expect(fixture.read("stderr").contains("has no timestamped output"))
  }
}

private struct NativeLogFixture {
  private let directory: URL
  private let executable: URL

  init() throws {
    executable = try composeExecutable()
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let container = directory.appendingPathComponent("container")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    do {
      try write(Self.container, to: "container")
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: container.path)
    } catch {
      remove()
      throw error
    }
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: directory.appendingPathComponent(path), options: .atomic)
  }

  func read(_ path: String) -> String {
    (try? String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8)) ?? ""
  }

  var output: String { read("stdout") }

  func inventory(_ records: [Value]) throws {
    try write(try Value.array(records).json(), to: "inventory")
  }

  func record(
    _ id: String, service: String = "app", index: Int = 1,
    running: Bool = false, restarted: Bool = false, oneOff: Bool = false,
    replacement: Bool = false, hasStarted: Bool = true
  ) -> Value {
    [
      "id": .string(id),
      "configuration": [
        "creationDate": replacement ? "2026-01-01T00:00:01Z" : "2026-01-01T00:00:00Z",
        "image": ["descriptor": ["digest": "sha256:fake"]],
        "labels": [
          Label.project: "logfixture", Label.service: .string(service),
          Label.number: .string(String(index)), Label.hash: "fixture-hash",
          Label.oneOff: .string(String(oneOff)),
        ],
      ],
      "status": [
        "state": running ? "running" : "stopped",
        "startedDate":
          hasStarted ? (restarted ? "2026-01-01T00:00:02Z" : "2026-01-01T00:00:01Z") : .null,
      ],
    ]
  }

  func launch(_ arguments: [String] = []) throws -> Process {
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = directory
    child.arguments = ["-p", "logfixture", "logs", "--follow", "--no-log-prefix"] + arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]
    try write("", to: "stdout")
    try write("", to: "stderr")
    let stdout = try FileHandle(forWritingTo: directory.appendingPathComponent("stdout"))
    let stderr = try FileHandle(forWritingTo: directory.appendingPathComponent("stderr"))
    defer {
      try? stdout.close()
      try? stderr.close()
    }
    child.standardOutput = stdout
    child.standardError = stderr
    try child.run()
    return child
  }

  func stop(_ child: Process) {
    try? write("", to: "release")
    if child.isRunning {
      kill(child.processIdentifier, SIGTERM)
      if !wait({ !child.isRunning }) { kill(child.processIdentifier, SIGKILL) }
    }
    child.waitUntilExit()
  }

  func wait(_ condition: () -> Bool) -> Bool {
    let deadline = ContinuousClock.now + .seconds(4)
    let timer = DispatchSemaphore(value: 0)
    while .now < deadline {
      if condition() { return true }
      _ = timer.wait(timeout: .now() + .milliseconds(20))
    }
    return condition()
  }

  func followerPIDs() throws -> [Int32] {
    try #require(wait { read("pids").split(separator: " ").count == 3 })
    let ids = read("pids").split(separator: " ").compactMap { Int32($0) }
    try #require(ids.count == 3)
    return ids
  }

  func checkFollowerExited() throws {
    checkFollowerExited(try followerPIDs())
  }

  func checkFollowerExited(_ ids: [Int32]) {
    #expect(
      wait {
        ids.allSatisfy { pid in
          var info = proc_bsdinfo()
          let size = Int32(MemoryLayout<proc_bsdinfo>.size)
          return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) != size
            || info.pbi_status == SZOMB
        }
      })
  }

  private func managedDirectory(_ record: Value) throws -> URL {
    let id = try #require(record["id"].string)
    return directory.appendingPathComponent(
      "Library/Application Support/container-compose/files/\(digest("logfixture"))/\(digest(id))")
  }

  func manage(_ record: Value, output: String) throws -> Int32 {
    let runtime = try managedDirectory(record)
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    let container = try ContainerRecord(record)
    let start = ObservedStart(
      instance: try #require(container.startIdentity), input: nil, terminal: false, disabled: false,
      supervisor: nil, output: nil)
    try JSONEncoder().encode(start).write(to: runtime.appendingPathComponent("observed.json"))
    try Data().write(to: runtime.appendingPathComponent("output.jsonl"))
    try appendManaged(record, output)
    let fd = open(
      runtime.appendingPathComponent("supervisor").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    if fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
    if fd >= 0 { close(fd) }
    throw POSIXError(.EIO)
  }

  func appendManaged(_ record: Value, _ output: String) throws {
    let log = try managedDirectory(record).appendingPathComponent("output.jsonl")
    let file = try FileHandle(forWritingTo: log)
    defer { try? file.close() }
    try file.seekToEnd()
    let chunk = LogChunk(time: Date(), error: false, bytes: Data(output.utf8))
    try file.write(contentsOf: try JSONEncoder().encode(chunk) + Data([0x0a]))
  }

  private static let container = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    $| = 1;
    my $command = shift;
    my $id = pop;
    sub read_file {
      my ($path) = @_;
      open my $file, '<', $path or die "$path: $!";
      return <$file>;
    }
    if ($command eq 'list') {
      my @inventory = read_file('inventory');
      open my $seen, '>', 'seen-inventory' or die $!;
      print {$seen} @inventory;
      close $seen;
      print @inventory;
      exit 0;
    }
    die "unexpected container command: $command" unless $command eq 'logs';
    my @lines = read_file($id);
    if (@ARGV && $ARGV[0] eq '-n') {
      splice @lines, 0, @lines > $ARGV[1] ? @lines - $ARGV[1] : 0;
    }
    print @lines;
    exit 0 unless grep { $_ eq '--follow' } @ARGV;
    alarm 8;
    my $helper = fork // die "fork: $!";
    if (!$helper) {
      alarm 8;
      my $grandchild = fork // die "fork: $!";
      if ($grandchild) {
        open my $pids, '>', 'pids.pending' or die $!;
        print {$pids} join(' ', getppid(), $$, $grandchild);
        close $pids;
        rename 'pids.pending', 'pids' or die $!;
        waitpid($grandchild, 0);
        exit 0;
      }
      alarm 8;
      select undef, undef, undef, 0.03 until -e 'release';
      exit 0;
    }
    if (-e 'fail') {
      select undef, undef, undef, 0.03 until -e 'pids';
      exit 93;
    }
    my $live = 0;
    while (!-e 'release') {
      print read_file('live') if !$live && ($live = -e 'live');
      select undef, undef, undef, 0.03;
    }
    waitpid($helper, 0);
    """#
}
