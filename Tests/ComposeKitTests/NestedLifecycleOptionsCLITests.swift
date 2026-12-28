import Darwin
import Foundation
import Testing

struct NestedLifecycleOptionsCLITests {
  private static let attached = [
    "up", "--no-recreate", "--pull", "never", "--timeout", "0", "--attach", "app",
  ]

  @Test(arguments: [false, true])
  func nestedShutdownKeepsHookOutputOutOfJSON(foreground: Bool) throws {
    let fixture = try NestedShutdownFixture(
      hooks: ["app": "noisy-fail"], other: foreground ? "aux" : "task")
    defer { fixture.remove() }
    let result = try fixture.invoke(
      foreground ? Self.attached : ["--progress=json", "wait", "--down-project", "task"],
      environment: foreground ? ["COMPOSE_PROGRESS": "json"] : [:]
    ) { child in
      if foreground {
        try #require(try fixture.event() == "R")
        try #require(kill(child.processIdentifier, SIGINT) == 0)
      }
    }

    #expect(result.status == (foreground ? 130 : 42))
    let rows = try result.error.split(separator: "\n").map { line in
      try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
    let errors = rows.filter { $0["error"] as? Bool == true }
    #expect(
      errors.map { $0["message"] as? String } == [
        "services.app.pre_stop[0] for container nested-app-1 exited with status 42"
      ])
    #expect(!result.error.contains("private hook diagnostic"))
  }

  @Test func foregroundSecondInterruptReleasesBlockedPreStopHook() throws {
    let fixture = try NestedShutdownFixture(hooks: ["app": "gate"], other: "aux")
    defer { fixture.remove() }
    let result = try fixture.invoke(Self.attached, environment: [:]) { child in
      try #require(try fixture.event() == "R")
      try #require(kill(child.processIdentifier, SIGINT) == 0)
      try #require(try fixture.event() == "A")
      try #require(kill(child.processIdentifier, SIGINT) == 0)
    }
    #expect(result.status == 130, Comment(rawValue: result.error))
    #expect(!result.error.contains("pre_stop"))
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("stopped-app").path))
  }

  @Test func foregroundInterruptReleasesPreStopDuringRecreate() throws {
    let fixture = try NestedShutdownFixture(hooks: ["app": "first-gate"], other: "aux")
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["up", "--force-recreate", "--pull", "never", "--timeout", "0", "app"], environment: [:]
    ) { child in
      try #require(try fixture.event() == "A")
      try #require(kill(child.processIdentifier, SIGINT) == 0)
    }
    #expect(result.status == 130, Comment(rawValue: result.error))
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("stopped-app").path))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("deleted-app").path))
  }

  @Test func foregroundShutdownForwardsSuccessfulPreStopOutput() throws {
    let fixture = try NestedShutdownFixture(hooks: ["app": "noisy-success"], other: "aux")
    defer { fixture.remove() }
    let result = try fixture.invoke(Self.attached, environment: [:]) { child in
      try #require(try fixture.event() == "R")
      try #require(kill(child.processIdentifier, SIGINT) == 0)
    }
    #expect(result.status == 130, Comment(rawValue: result.error))
    #expect(result.output.contains("hook wrote before stopping"))
  }

  @Test func foregroundPostStartKeepsGuestOutputOffJSONProgressAndDoesNotReadInput() throws {
    let fixture = try NestedShutdownFixture(
      hooks: [:], other: "aux", postStart: "read-input", stopped: true)
    defer { fixture.remove() }
    let result = try fixture.invoke(
      Self.attached + ["app"], environment: ["COMPOSE_PROGRESS": "json"],
      input: Data("caller input".utf8)
    ) { _ in }

    #expect(result.status == 42, Comment(rawValue: result.error))
    #expect(result.output.contains("hook stderr at EOF"))
    let rows = try result.error.split(separator: "\n").map { line in
      try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
    let errors = rows.filter { $0["error"] as? Bool == true }
    #expect(
      errors.last?["message"] as? String
        == "services.app.post_start[0] for container nested-app-1 exited with status 42")
  }

  @Test func foregroundInterruptReleasesBlockedPostStartHook() throws {
    let fixture = try NestedShutdownFixture(
      hooks: [:], other: "aux", postStart: "gate", stopped: true)
    defer { fixture.remove() }
    let result = try fixture.invoke(Self.attached + ["app"], environment: [:]) { child in
      try #require(try fixture.event() == "A")
      try #require(kill(child.processIdentifier, SIGINT) == 0)
    }
    #expect(result.status == 130, Comment(rawValue: result.error))
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("stopped-app").path))
  }

  @Test(arguments: [1, 2])
  func foregroundShutdownHonorsTheResolvedParallelLimit(_ limit: Int) throws {
    let fixture = try NestedShutdownFixture(hooks: ["app": "gate", "aux": "gate"], other: "aux")
    defer { fixture.remove() }
    let root = limit == 1 ? [] : ["--parallel", String(limit)]
    let result = try fixture.invoke(
      root + Self.attached, environment: ["COMPOSE_PARALLEL_LIMIT": "1"]
    ) { child in
      try #require(try fixture.event() == "R")
      try #require(kill(child.processIdentifier, SIGINT) == 0)
      let first = try #require(try fixture.event())
      if limit == 1 {
        try #require(try fixture.event(timeout: 500) == nil)
        try fixture.releaseHook()
      }
      let second = try #require(try fixture.event())
      try #require(Set([first, second]) == ["A", "B"])
      if limit == 2 { try fixture.releaseHook() }
      try fixture.releaseHook()
    }
    #expect(result.status == 130, Comment(rawValue: result.error))
    #expect(!result.error.contains("pre_stop"))
  }
}

private struct NestedShutdownFixture {
  let directory: URL
  let other: String
  private let events: FileHandle
  private let hookGate: FileHandle
  private let logGate: FileHandle

  init(
    hooks: [String: String], other: String, postStart: String? = nil, stopped: Bool = false
  ) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    self.directory = directory
    self.other = other
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    do {
      func fifo(_ name: String) throws -> FileHandle {
        let path = directory.appendingPathComponent(name).path
        try #require(mkfifo(path, 0o600) == 0)
        let fd = open(path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      }
      events = try fifo("events")
      hookGate = try fifo("release-hook")
      logGate = try fifo("release-logs")
      var model = "name: nested\nservices:\n"
      for service in ["app", other] {
        model += "  \(service):\n    image: alpine\n    network_mode: none\n"
        if let hook = hooks[service] { model += "    pre_stop: [{command: [\(hook)]}]\n" }
        if service == "app", let postStart {
          model += "    post_start: [{command: [\(postStart)]}]\n"
        }
      }
      if stopped { try Data().write(to: directory.appendingPathComponent("stopped-app")) }
      try Data(model.utf8).write(to: directory.appendingPathComponent("compose.yaml"))
      let backend = directory.appendingPathComponent("container")
      try Data(Self.backend.utf8).write(to: backend)
      try #require(chmod(backend.path, 0o700) == 0)
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func event(timeout: Int32 = 8_000) throws -> String? {
    var descriptor = pollfd(fd: events.fileDescriptor, events: Int16(POLLIN), revents: 0)
    let ready = poll(&descriptor, 1, timeout)
    try #require(ready >= 0)
    guard ready > 0, let byte = try events.read(upToCount: 1) else { return nil }
    return String(decoding: byte, as: UTF8.self)
  }

  func releaseHook() throws { try hookGate.write(contentsOf: Data([1])) }

  func invoke(
    _ arguments: [String], environment: [String: String], input: Data? = nil,
    whileRunning: (Process) throws -> Void
  ) throws -> (status: Int32, error: String, output: String) {
    let child = Process()
    child.executableURL = try composeExecutable()
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path, "TMPDIR": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "NESTED_OTHER_SERVICE": other,
    ].merging(environment) { _, supplied in supplied }
    let inputPath = directory.appendingPathComponent("stdin")
    let outputPath = directory.appendingPathComponent("stdout")
    if let input { try input.write(to: inputPath) }
    let stdin = try input.map { _ in try FileHandle(forReadingFrom: inputPath) }
    defer { try? stdin?.close() }
    child.standardInput = stdin ?? FileHandle.nullDevice
    try Data().write(to: outputPath)
    let stdout = try FileHandle(forWritingTo: outputPath)
    defer { try? stdout.close() }
    child.standardOutput = stdout
    let diagnostics = directory.appendingPathComponent("stderr")
    try Data().write(to: diagnostics)
    let stderr = try FileHandle(forWritingTo: diagnostics)
    defer { try? stderr.close() }
    child.standardError = stderr
    let finished = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in finished.signal() }
    try child.run()
    defer {
      try? releaseHook()
      try? releaseHook()
      try? logGate.write(contentsOf: Data("release\n".utf8))
      if child.isRunning {
        child.interrupt()
        if finished.wait(timeout: .now() + .seconds(5)) == .timedOut, child.isRunning {
          kill(child.processIdentifier, SIGKILL)
          child.waitUntilExit()
        }
      }
    }
    try whileRunning(child)
    try #require(finished.wait(timeout: .now() + .seconds(8)) == .success)
    return (
      child.terminationStatus, try String(contentsOf: diagnostics, encoding: .utf8),
      try String(contentsOf: outputPath, encoding: .utf8)
    )
  }

  private static let backend = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use JSON::PP;
    alarm 25;
    my ($action, @args) = @ARGV;
    my $id = $args[-1] // '';
    sub event {
      open my $events, '>', 'events' or die $!;
      syswrite $events, $_[0];
    }
    sub gate {
      open my $release, '<', $_[0] or die $!;
      sysread($release, my $byte, 1) == 1 or die "missing release";
    }
    if ($action eq 'list') {
      my @records;
      for my $service ('app', $ENV{NESTED_OTHER_SERVICE}) {
        next if -f "deleted-$service";
        my $state = -f "stopped-$service" || $service eq 'task' ? 'stopped' : 'running';
        push @records, {
          id => "nested-$service-1",
          status => { state => $state, startedDate => '2026-01-01T00:00:01Z', exitCode => 0 },
          configuration => {
            creationDate => '2026-01-01T00:00:00Z',
            labels => {
              'com.docker.compose.project' => 'nested', 'com.docker.compose.service' => $service,
              'com.docker.compose.container-number' => '1', 'com.docker.compose.config-hash' => 'fixture',
            },
          },
        };
      }
      print encode_json(\@records);
    } elsif ($action eq 'network' || $action eq 'volume') {
      print '[]';
    } elsif ($action eq 'image') {
      print '[{"configuration":{"descriptor":{"digest":"sha256:' . ('a' x 64) . '"}},"variants":[]}]';
    } elsif ($action eq 'logs' && grep { $_ eq '--follow' } @args) {
      event('R');
      gate('release-logs');
    } elsif ($action eq 'start' && $id eq 'nested-app-1') {
      unlink 'stopped-app' or die $!;
    } elsif ($action eq 'exec') {
      if ($id eq 'noisy-fail') {
        print STDERR "private hook diagnostic\n";
        exit 42;
      }
      if ($id eq 'noisy-success') {
        print "hook wrote before stopping\n";
        exit 0;
      }
      if ($id eq 'read-input') {
        my $read = sysread(STDIN, my $byte, 1);
        die "failed to read hook stdin" unless defined $read;
        print STDERR $read == 0 ? "hook stderr at EOF\n" : "hook read caller stdin\n";
        exit 96 unless $read == 0;
        exit 42;
      }
      if ($id eq 'first-gate') {
        exit 0 if -f 'first-hook-ran';
        open my $marker, '>', 'first-hook-ran' or die $!;
        close $marker or die $!;
      } else {
        die "unexpected hook" unless $id eq 'gate';
      }
      my ($container) = grep { /^nested-/ } @args;
      event($container eq 'nested-aux-1' ? 'B' : 'A');
      gate('release-hook');
    } elsif ($action =~ /^(?<operation>kill|stop|delete)$/) {
      my $marker = $+{operation} eq 'delete' ? 'deleted' : 'stopped';
      die "unexpected container" unless $id =~ /^nested-(?<service>.*)-1$/;
      open my $file, '>', "$marker-$+{service}" or die $!;
    } else {
      die "unexpected native command: $action @args";
    }
    """#
}
