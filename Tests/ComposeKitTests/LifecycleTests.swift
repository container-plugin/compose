import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct LifecycleTests {
  @Test(arguments: [["stop"], ["kill", "--signal", "TERM", "--"]])
  func stoppingReplicaWithAnAbandonedGateDoesNotBlock(_ command: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    let id = "lifecycle-db-1"
    try checkAbandonedFixtureGate(
      in: fixture.directory, gate: "records/\(id).json.release", command: command + [id])
  }

  @Test func listingWithAnAbandonedStartGateDoesNotBlock() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    try checkAbandonedFixtureGate(
      in: fixture.directory, gate: "records/lifecycle-db-1.json.start-gate", command: ["list"])
  }

  @Test func attachedReplicaDoesNotBlockOnAnAbandonedPeerGate() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db", "web"])
    try Data().write(to: fixture.directory.appendingPathComponent("release-db-from-web"))
    let peerGate = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json.release")
    try #require(mkfifo(peerGate.path, 0o600) == 0)

    let attached = Process()
    attached.executableURL = fixture.directory.appendingPathComponent("container")
    attached.arguments = ["start", "--attach", "lifecycle-web-1"]
    attached.standardInput = FileHandle.nullDevice
    attached.standardOutput = FileHandle.nullDevice
    attached.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    attached.terminationHandler = { _ in finished.signal() }
    try attached.run()
    defer {
      if attached.isRunning { kill(attached.processIdentifier, SIGKILL) }
      attached.waitUntilExit()
    }
    try #require(
      fixture.waitForOutput(#""state":"running""#, file: "records/lifecycle-web-1.json"))
    let release = fixture.directory.appendingPathComponent("records/lifecycle-web-1.json.release")
    let fd = open(release.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    defer { close(fd) }
    let gate = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try gate.write(contentsOf: Data("37\n".utf8))
    try #require(finished.wait(timeout: .now() + .seconds(5)) == .success)
    #expect(attached.terminationReason == .exit && attached.terminationStatus == 37)
  }

  @Test(arguments: ["runtime", "replica", "logs", "initial-start"], [false, true])
  func removingLifecycleFixturesReleasesAttachedReaders(_ gate: String, _ lostDirectory: Bool)
    throws
  {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    let logSeed = "logging reader ready\n"
    switch gate {
    case "runtime": try fixture.holdAttachedForRuntimeReset()
    case "replica":
      try fixture.exitOnStart()
      try Data().write(to: fixture.directory.appendingPathComponent("hold-first-start"))
    case "initial-start":
      try fixture.exitOnStart()
      let gate = fixture.directory.appendingPathComponent("start-release")
      try #require(mkfifo(gate.path, 0o600) == 0)
    default: try fixture.prepareLogGate(seed: logSeed)
    }
    let attached = Process()
    attached.executableURL = fixture.directory.appendingPathComponent("container")
    attached.arguments = ["start", "--attach", "lifecycle-db-1"]
    let outputName = "attached-reader-output"
    let output = fixture.directory.appendingPathComponent(outputName)
    try Data().write(to: output)
    let stdout = try FileHandle(forWritingTo: output)
    defer { try? stdout.close() }
    attached.standardOutput = stdout
    attached.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    attached.terminationHandler = { _ in finished.signal() }
    try attached.run()
    defer {
      if attached.isRunning {
        kill(attached.processIdentifier, SIGKILL)
        attached.waitUntilExit()
      }
    }
    var writer: Int32 = -1
    defer { if writer >= 0 { close(writer) } }
    if gate == "initial-start" {
      let fifo = fixture.directory.appendingPathComponent("start-release")
      let poll = DispatchSemaphore(value: 0)
      let deadline = DispatchTime.now() + .seconds(5)
      repeat {
        writer = open(fifo.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        if writer >= 0 { break }
        try #require(errno == ENXIO)
        _ = poll.wait(timeout: .now() + .milliseconds(20))
      } while DispatchTime.now() < deadline
      try #require(writer >= 0)
    } else {
      try #require(
        fixture.waitForOutput(#""state":"running""#, file: "records/lifecycle-db-1.json"))
    }
    if gate == "logs" {
      try #require(fixture.waitForOutput(logSeed, file: outputName, timeout: .seconds(5)))
    }
    try #require(attached.isRunning)
    if lostDirectory {
      try FileManager.default.removeItem(at: fixture.directory)
    } else {
      fixture.remove()
    }
    try #require(finished.wait(timeout: .now() + 5) == .success)
    #expect(attached.terminationStatus == 0)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
  }

  @Test func abandonedLogPayloadDoesNotBlockAttachedReader() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    try fixture.prepareLogGate(seed: "logging reader ready\n")
    let payload = fixture.directory.appendingPathComponent("abandoned-output")
    try #require(mkfifo(payload.path, 0o600) == 0)

    let attached = Process()
    attached.executableURL = fixture.directory.appendingPathComponent("container")
    attached.arguments = ["start", "--attach", "lifecycle-db-1"]
    attached.standardInput = FileHandle.nullDevice
    attached.standardOutput = FileHandle.nullDevice
    attached.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    attached.terminationHandler = { _ in finished.signal() }
    try attached.run()
    let identity = AttachedProcessIdentity(attached)
    defer {
      identity?.stop()
      if attached.isRunning { kill(attached.processIdentifier, SIGKILL) }
      attached.waitUntilExit()
    }
    try #require(identity?.group == attached.processIdentifier)
    try #require(
      fixture.waitForOutput(#""state":"running""#, file: "records/lifecycle-db-1.json"))
    try fixture.releaseLogGate("abandoned-output\nfinish")
    try #require(finished.wait(timeout: .now() + .seconds(5)) == .success)
    #expect(attached.terminationReason == .exit && attached.terminationStatus == 0)
  }

  @Test(arguments: [
    "--abort-on-container-exit", "--abort-on-container-failure", "--exit-code-from",
  ])
  func foregroundExitMonitoringRetainsLogsAndTheTriggeringStatus(_ flag: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    let selection = flag == "--exit-code-from" ? [flag, "db"] : [flag]
    let result = try fixture.invoke(["up", "--no-log-prefix"] + selection + ["db"])
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(result.output == "first\nsecond\n")
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [("db", 41), ("web", 143)])
  func foregroundMonitorsAReusedReplicaAndRespectsNoAttach(service: String, status: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try Data().write(to: fixture.directory.appendingPathComponent("release-db-from-web"))
    try fixture.succeeds(["up", "-d", "db"])
    let result = try fixture.invoke([
      "up", "--exit-code-from", service, "--no-attach", "web", "--no-log-prefix",
    ])
    #expect(result.status == status, Comment(rawValue: result.error))
    #expect(result.output.contains("reused replica"))
    #expect(!result.output.contains("hidden output"))
    let actions = try fixture.takeActions()
    #expect(actions.filter { $0 == "start lifecycle-db-1" }.count == 1)
    #expect(actions.contains("kill TERM lifecycle-web-1"))
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [["--attach", "db"], ["--no-attach", "web"]])
  func foregroundWaitsForNamedServiceAfterTheLastVisibleExit(flags: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try Data().write(to: fixture.directory.appendingPathComponent("release-db-from-web"))
    let up = try fixture.launch(
      ["up", "--menu=false", "--no-log-prefix"] + flags + ["db", "web"], capture: "foreground-")
    defer {
      if up.child.isRunning {
        kill(up.child.processIdentifier, SIGINT)
        _ = try? fixture.result(up, timeout: .seconds(8))
      }
      try? fixture.succeeds(["down"])
    }
    try #require(
      fixture.waitForOutput("reused replica", file: "foreground-output", timeout: .seconds(8)))
    let exited = try fixture.waitForDatabaseExit()
    try #require(exited["ExitCode"] == 41)
    try #require(up.child.isRunning)
    let gate = fixture.directory.appendingPathComponent("records/lifecycle-web-1.json.release")
    let input = try FileHandle(forUpdating: gate)
    defer { try? input.close() }
    try input.write(contentsOf: Data("37\n".utf8))
    let result = try fixture.result(up, timeout: .seconds(8))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "reused replica\n")
    #expect(!result.error.contains("Aborting"))
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
    #expect(try !fixture.takeActions().contains { $0.hasPrefix("kill ") })
  }

  @Test func foregroundRelaysAnAttachedDependencyTailWhenTheNamedServiceExits() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "web"])
    for id in ["lifecycle-db-1", "lifecycle-web-1"] {
      var record = try fixture.record(id)
      record["status"]["state"] = "running"
      record["status"]["startedDate"] = "2026-01-01T01:00:00Z"
      try Data(record.json().utf8).write(
        to: fixture.directory.appendingPathComponent("records/\(id).json"), options: .atomic)
    }
    let request = fixture.directory.appendingPathComponent("foreground-tail-request")
    let ack = fixture.directory.appendingPathComponent("foreground-tail-ack")
    try #require(mkfifo(request.path, 0o600) == 0)
    try #require(mkfifo(ack.path, 0o600) == 0)
    defer {
      closeFixturePipe(request)
      closeFixturePipe(ack)
    }

    let up = try fixture.launch(["up", "--menu=false", "--no-log-prefix", "--attach", "db", "web"])
    let result = try fixture.result(up, timeout: .seconds(8))
    try #require(result.status == 0, Comment(rawValue: result.error))
    let sent = try String(
      contentsOf: fixture.directory.appendingPathComponent("foreground-tail-sent"), encoding: .utf8)
    try #require(!sent.isEmpty)
    #expect(result.output == "dependency attached\n" + sent)
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "running")
    #expect(try !fixture.takeActions().contains { $0.hasPrefix("kill ") })
  }

  @Test func detachedStartRetainsStatusAndTimestampedOutputUntilRemoval() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.succeeds(["up", "-d", "db"])
    let wait = try fixture.invoke(["wait", "db"])
    try #require(wait.status == 37, Comment(rawValue: wait.error))
    let logs = try fixture.invoke(["logs", "-t", "--no-log-prefix", "--since", "2m", "db"])
    try #require(logs.status == 0, Comment(rawValue: logs.error))
    let lines = logs.output.split(separator: "\n")
    try #require(lines.count == 2)
    #expect(lines[0].hasSuffix(" first"))
    #expect(lines[1].hasSuffix(" second"))
    let stamp = String(lines[0].prefix { $0 != " " })
    #expect(containerDate(stamp) != nil)
    let tail = try fixture.invoke(["logs", "--tail=1", "--no-log-prefix", "db"])
    #expect(tail.output == "second\n")
    let past = try fixture.invoke(["logs", "--until=1h", "db"])
    #expect(past.status == 0 && past.output.isEmpty)
    let reversed = try fixture.invoke(["logs", "--since=1m", "--until=2m", "db"])
    #expect(reversed.status == 0 && reversed.output.isEmpty)
    let invalid = try fixture.invoke(["logs", "--since=example", "db"])
    #expect(invalid.status != 0 && invalid.output.isEmpty)
    for count in ["", "-1", "-2", "example"] {
      let history = try fixture.invoke([
        "logs", "--since=", "--until=", "--tail=\(count)", "--no-log-prefix", "db",
      ])
      #expect(history.status == 0 && history.output == "first\nsecond\n")
    }
    try fixture.succeeds(["down"])
    let events = try fixture.invoke([
      "-p", "lifecycle", "events", "--json", "--since=1h", "--until=-1s", "db",
    ])
    let history = try events.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(history.map { $0["action"] } == ["create", "start", "die", "destroy"])
    #expect(history.first { $0["action"] == "die" }?["attributes"]["exitCode"] == "37")
  }

  @Test func projectLogReplaySkipsReplicasThatHaveNeverStarted() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    defer { try? fixture.succeeds(["down"]) }
    try fixture.exitOnStart()
    try fixture.succeeds(["start", "db"])
    try #require(try fixture.invoke(["wait", "db"]).status == 37)

    let created = try fixture.invoke(["ps", "--status", "created", "--quiet"])
    try #require(created.status == 0, Comment(rawValue: created.error))
    try #require(created.output == "lifecycle-web-1\n")

    let flags = ["logs", "--no-log-prefix"]
    let replay = try fixture.invoke(flags + ["--timestamps"])
    #expect(replay.status == 0, Comment(rawValue: replay.error))
    let lines = replay.output.split(separator: "\n")
    #expect(lines.count == 2)
    for (line, message) in zip(lines, ["first", "second"]) {
      let fields = line.split(separator: " ", maxSplits: 1)
      try #require(fields.count == 2)
      #expect(containerDate(String(fields[0])) != nil)
      #expect(String(fields[1]) == message)
    }

    let past = "2000-01-01T00:00:00Z"
    let future = "2100-01-01T00:00:00Z"
    for (bounds, expected) in [
      (["--since=\(past)", "--until=\(future)"], "first\nsecond\n"),
      (["--since=\(future)"], ""),
      (["--until=\(past)"], ""),
    ] {
      let bounded = try fixture.invoke(flags + bounds)
      #expect(bounded.status == 0 && bounded.output == expected, Comment(rawValue: bounded.error))
    }
  }

  @Test func replayKeepsNativeOutputWhenAppleLosesTheStartDate() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let output = try fixture.prepareNativeWaitLog()
    defer { try? fixture.succeeds(["down"]) }
    let id = "lifecycle-db-1"
    let record = fixture.directory.appendingPathComponent("records/\(id).json")
    var snapshot = try fixture.record(id)
    snapshot["status"] = ["state": "stopped", "networks": []]
    try snapshot.json().write(to: record, atomically: true, encoding: .utf8)
    try Data("retained native output\n".utf8).write(to: output)

    let replay = try fixture.invoke(["logs", "--no-log-prefix"])
    #expect(replay.status == 0 && replay.output == "retained native output\n")
    let tail = try fixture.invoke(["logs", "--no-log-prefix", "--tail=1", "db"])
    #expect(tail.status == 0 && tail.output == replay.output)
    let until = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3))
    let followed = try fixture.invoke([
      "logs", "--no-log-prefix", "--follow", "--until", until, "db",
    ])
    #expect(followed.status != 0 && followed.output.isEmpty)
    #expect(followed.error.contains("no timestamped output for \(id)"))

    for flag in ["--timestamps", "--since=2000-01-01T00:00:00Z", "--until=2100-01-01T00:00:00Z"] {
      let filtered = try fixture.invoke(["logs", flag, "db"])
      #expect(filtered.status != 0 && filtered.output.isEmpty)
      #expect(filtered.error.contains("no timestamped output for \(id)"))

      let empty = try fixture.invoke(["logs", flag, "web"])
      #expect(empty.status == 0 && empty.output.isEmpty && empty.error.isEmpty)
    }
  }

  @Test func logsUseDockerTimestampGrammarAndExactReplayBounds() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.succeeds(["up", "-d", "db"])
    defer { try? fixture.succeeds(["down"]) }
    try #require(try fixture.invoke(["wait", "db"]).status == 37)
    let output = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent == "output.jsonl" })
    try Data(
      """
      {"time":788918400,"error":false,"bytes":"Ym91bmRhcnkK"}
      {"time":788918400.5,"error":false,"bytes":"bGF0ZXIK"}

      """.utf8
    ).write(to: output)
    let flags = ["logs", "--no-log-prefix", "db"]
    for (since, until, expected) in [
      ("+1767225600", "1767225600", "boundary\n"),
      ("2026-01-01T00:00:00.000000001Z", "1767225601", "later\n"),
      ("2026-01-01T00:00:00,5Z", "", "later\n"),
      (".5h", "", ""),
      ("", "1.s", "boundary\nlater\n"),
      ("", "1\u{03BC}s", "boundary\nlater\n"),
      ("", "2562047h47m16.854775807s", ""),
    ] {
      let result = try fixture.invoke(flags + ["--since=\(since)", "--until=\(until)"])
      #expect(result.status == 0 && result.output == expected, Comment(rawValue: result.error))
    }
    for value in [
      "1d", "1w", "9223372036854775808", "2026-02-30", "2562047h47m16.854775808s",
    ] {
      for command in ["logs", "events"] {
        let result = try fixture.invoke([command, "--until=\(value)", "db"])
        #expect(result.status != 0 && result.output.isEmpty && result.error.contains("--until"))
      }
    }
    let followed = try fixture.invoke(flags + ["--follow", "--until=1767225600"])
    #expect(followed.status == 0 && followed.output == "boundary\n")
  }

  @Test func implicitLogsUseAttachableServicesWhenThereAreAny() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, attach: false}}")
    try fixture.exitOnStart()
    try fixture.succeeds(["up", "-d"])
    try #require(try fixture.invoke(["wait", "db"]).status == 37)

    let logs = try fixture.invoke(["logs", "--no-log-prefix"])
    #expect(logs.status == 0, Comment(rawValue: logs.error))
    #expect(logs.output == "first\nsecond\n")
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, attach: false}
        web: {image: 'alpine:web', network_mode: none}
      """)
    let implicit = try fixture.invoke(["logs", "--no-log-prefix"])
    #expect(implicit.status == 0, Comment(rawValue: implicit.error))
    #expect(implicit.output.isEmpty)
    let explicit = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(explicit.status == 0, Comment(rawValue: explicit.error))
    #expect(explicit.output == logs.output)
    try fixture.succeeds(["down"])
  }

  @Test func managedLogTailSelectsRecordsBeforeApplyingTimeFilters() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareLogGate(seed: "old-one\nold-two\nleft-")
    try Data("right\nnew-one\nnew-two\n".utf8).write(
      to: fixture.directory.appendingPathComponent("new-output"))
    try fixture.succeeds(["up", "-d", "db"])
    defer { try? fixture.succeeds(["down"]) }
    let follower = try fixture.launch(["logs", "--follow", "--no-log-prefix", "db"])
    defer {
      if follower.child.isRunning {
        kill(follower.child.processIdentifier, SIGKILL)
        follower.child.waitUntilExit()
      }
    }
    try #require(fixture.waitForOutput("old-two\n"))
    let cutoff = String(Date().timeIntervalSince1970)
    try fixture.releaseLogGate("new-output")
    try #require(fixture.waitForOutput("new-two\n"))
    try fixture.releaseLogGate("finish")
    try #require(fixture.result(follower).status == 0)

    let filtered = try fixture.invoke(["logs", "--no-log-prefix", "--until", cutoff, "db"])
    #expect(filtered.status == 0 && filtered.output == "old-one\nold-two\n")
    let since = try fixture.invoke(["logs", "--no-log-prefix", "--since", cutoff, "db"])
    #expect(since.status == 0 && since.output == "left-right\nnew-one\nnew-two\n")
    let tail = try fixture.invoke(
      ["logs", "--no-log-prefix", "--tail", "1", "--until", cutoff, "db"])
    #expect(tail.status == 0 && tail.output.isEmpty)
  }

  @Test func detachedOutputCannotFollowAnUnobservedRestart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.succeeds(["up", "-d", "db"])
    try #require(try fixture.invoke(["wait", "db"]).status == 37)
    let record = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json")
    var entry = try Value.parseJSON(String(contentsOf: record, encoding: .utf8))
    entry["status"]["startedDate"] = "2026-02-01T01:00:00Z"
    try entry.json().write(to: record, atomically: true, encoding: .utf8)
    for flag in ["--timestamps", "--since=2000-01-01T00:00:00Z", "--until=2100-01-01T00:00:00Z"] {
      let logs = try fixture.invoke(["logs", flag, "db"])
      #expect(logs.status != 0 && logs.output.isEmpty)
      #expect(logs.error.contains("no timestamped output for lifecycle-db-1"))
    }
    #expect(try fixture.invoke(["wait", "db"]).status == 0)
  }

  @Test func attachWaitsForTheSupervisorToPublishTheInputChannel() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, stdin_open: true}}")
    try fixture.succeeds(["create", "db"])
    defer { try? fixture.succeeds(["down"]) }
    let gate = fixture.directory.appendingPathComponent("observer-release")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let release = try FileHandle(forUpdating: gate)
    defer { try? release.close() }
    try fixture.prepareLogGate()
    let start = try fixture.launch(["start", "db"])
    defer {
      try? release.write(contentsOf: Data("go\n".utf8))
      closeFixturePipe(fixture.directory.appendingPathComponent("logging-gate"))
    }
    _ = try fixture.waitForAction(prefix: "observer waiting")
    let input = Pipe()
    try input.fileHandleForWriting.write(contentsOf: Data("ready~\n".utf8))
    try input.fileHandleForWriting.close()
    let attachment = try fixture.launch(
      ["attach", "--detach-keys=~", "db"], capture: "attach-", input: input.fileHandleForReading)
    _ = try fixture.waitForAction(prefix: "inventory \(attachment.child.processIdentifier) started")
    try release.write(contentsOf: Data("go\n".utf8))
    try #require(try fixture.result(start).status == 0)
    try fixture.releaseLogGate("read-input")
    _ = try fixture.waitForAction(prefix: "got input ready~")
    try fixture.releaseLogGate("finish")
    let result = try fixture.result(attachment, timeout: .seconds(8))
    try #require(result.status == 0, Comment(rawValue: result.error))
  }

  @Test func foregroundUpAttachesToAnExistingStartWithoutReplayingItsHistory() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareLogGate(seed: "earlier output\n")
    try Data("live output\n".utf8).write(
      to: fixture.directory.appendingPathComponent("attach-ready"))
    try fixture.succeeds(["up", "-d", "db"])
    var guestFinished = false
    defer {
      if !guestFinished { try? fixture.releaseLogGate("finish") }
      try? fixture.succeeds(["down"])
    }
    let history = try fixture.launch(
      ["logs", "--follow", "--no-log-prefix", "db"], capture: "history-")
    defer {
      if history.child.isRunning {
        kill(history.child.processIdentifier, SIGKILL)
        history.child.waitUntilExit()
      }
    }
    try #require(fixture.waitForOutput("earlier output\n", file: "history-output"))
    let up = try fixture.launch(["up", "--attach", "db", "--no-log-prefix", "db"])
    defer {
      if up.child.isRunning {
        kill(up.child.processIdentifier, SIGKILL)
        up.child.waitUntilExit()
      }
    }
    try fixture.awaitLiveOutput("live output\n", file: "output")
    try fixture.releaseLogGate("finish")
    guestFinished = true
    let result = try fixture.result(up)
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(Set(result.output.split(separator: "\n")) == ["live output"])
    #expect(try fixture.result(history).status == 0)
    #expect(try fixture.takeActions().filter { $0 == "start lifecycle-db-1" }.count == 1)
  }

  @Test(arguments: [("json-file", false), ("none", false), ("json-file", true)])
  func attachDoesNotReadOutputFromTheNextStart(driver: String, lostObserver: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: any, max_attempts: 1}
          logging: {driver: \(driver)}
      """)
    try fixture.prepareLogGate()
    try Data("attached\n".utf8).write(to: fixture.directory.appendingPathComponent("attach-ready"))
    try fixture.succeeds(["up", "-d", "db"])
    let attachment = try fixture.launch(["attach", "--no-stdin", "db"], capture: "attach-")
    var guestFinished = false
    defer {
      if attachment.child.isRunning {
        kill(attachment.child.processIdentifier, SIGKILL)
        attachment.child.waitUntilExit()
      }
      if !guestFinished { try? fixture.releaseLogGate("finish") }
      try? fixture.succeeds(["down"])
    }
    try fixture.awaitLiveOutput("attached\n", file: "attach-output")
    try #require(kill(attachment.child.processIdentifier, SIGSTOP) == 0)
    _ = try fixture.takeActions()
    if lostObserver { try fixture.terminateSupervisionProcess("__observe_start") }
    try fixture.releaseLogGate(lostObserver ? "finish" : "finish:43")
    _ = try fixture.waitForAction(prefix: "start lifecycle-db-1")
    try fixture.releaseLogGate("finish:0")
    try fixture.succeeds(["wait", "db"])
    guestFinished = true
    try #require(kill(attachment.child.processIdentifier, SIGCONT) == 0)
    let result = try fixture.result(attachment)
    #expect(result.status == (lostObserver ? 0 : 43), Comment(rawValue: result.error))
    #expect(
      result.output.split(separator: "\n").filter { $0 == "after" }.count
        == (lostObserver ? 0 : 1))
  }

  @Test(arguments: [true, false])
  func attachPreservesRawOutputAndExitStatusDespiteLogPolicy(rotating: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let deploy = rotating ? "{restart_policy: {condition: any, max_attempts: 1}}" : "{}"
    let policy =
      rotating ? "max-size: 1, max-file: '1'" : "mode: non-blocking, max-buffer-size: 64"
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy: \(deploy)
          logging: {driver: json-file, options: {\(policy)}}
      """)
    let ready = Data("attached\n".utf8)
    let stdout =
      rotating
      ? Data("first\nsecond\n".utf8) + Data([0x00, 0xff]) : Data(repeating: 0xff, count: 32_768)
    let stderr = Data([0xfe, 0x00])
    try fixture.prepareLogGate()
    try ready.write(to: fixture.directory.appendingPathComponent("attach-ready"))
    try stdout.write(to: fixture.directory.appendingPathComponent("out-payload"))
    try stderr.write(to: fixture.directory.appendingPathComponent("err-payload"))
    try fixture.succeeds(["up", "-d", "db"])
    var guestFinished = false
    defer {
      if !guestFinished { try? fixture.releaseLogGate("teardown") }
      try? fixture.succeeds(["down"])
    }
    let attachment = try fixture.launch(["attach", "--no-stdin", "--sig-proxy=false", "db"])
    defer {
      if attachment.child.isRunning {
        kill(attachment.child.processIdentifier, SIGKILL)
        attachment.child.waitUntilExit()
      }
    }
    try fixture.awaitLiveOutput("attached\n", file: "output")
    try #require(kill(attachment.child.processIdentifier, SIGSTOP) == 0)
    let spool: FileHandle?
    if rotating {
      let path = try #require(
        fixture.managedOutputFiles().first { $0.lastPathComponent.hasPrefix("attachment-") })
      spool = try FileHandle(forReadingFrom: path)
    } else {
      spool = nil
    }
    defer { try? spool?.close() }
    _ = try fixture.takeActions()
    try fixture.releaseLogGate("out-payload")
    try fixture.releaseLogGate("err-payload")
    try fixture.releaseLogGate("finish:43")
    let previousEnd: UInt64?
    if let spool {
      _ = try fixture.waitForAction(prefix: "start lifecycle-db-1")
      previousEnd = try spool.seekToEnd()
      try Data("next start\n".utf8).write(to: fixture.directory.appendingPathComponent("out-next"))
      try fixture.releaseLogGate("out-next")
      try fixture.releaseLogGate("finish")
    } else {
      previousEnd = nil
    }
    let waited = try fixture.result(fixture.launch(["wait", "db"], capture: "wait-"))
    guestFinished = true
    #expect(waited.status == (rotating ? 0 : 43), Comment(rawValue: waited.error))
    if let spool, let previousEnd {
      let history = try fixture.result(
        fixture.launch(["logs", "--no-log-prefix", "db"], capture: "history-"))
      #expect(history.status == 0 && history.output == "next start\n")
      #expect(
        try spool.seekToEnd() == previousEnd,
        "paused attachment accumulated output from the next start")
    }
    try #require(kill(attachment.child.processIdentifier, SIGCONT) == 0)
    try #require(attachment.finished.wait(timeout: .now() + .seconds(10)) == .success)
    #expect(attachment.child.terminationStatus == 43)
    var output = try Data(contentsOf: attachment.output)
    while output.starts(with: ready) { output.removeFirst(ready.count) }
    #expect(output == stdout + Data("after\n".utf8))
    #expect(try Data(contentsOf: attachment.diagnostics) == stderr)
  }

  @Test(arguments: [false, true])
  func attachmentDrainsAfterRemovalOrReplacement(_ replaced: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, logging: {driver: none}}}")
    try fixture.prepareLogGate()
    defer {
      closeFixturePipe(fixture.directory.appendingPathComponent("logging-gate"))
      try? fixture.succeeds(["down"])
    }
    let ready = "attached\n"
    try Data(ready.utf8).write(to: fixture.directory.appendingPathComponent("attach-ready"))
    try Data("old output\n".utf8).write(to: fixture.directory.appendingPathComponent("out-old"))
    try Data("old diagnostic".utf8).write(to: fixture.directory.appendingPathComponent("err-old"))
    try fixture.succeeds(["up", "-d", "db"])
    let attachment = try fixture.launch(
      ["attach", "--no-stdin", "--sig-proxy=false", "db"], capture: "drain-")
    defer {
      if attachment.child.isRunning {
        kill(attachment.child.processIdentifier, SIGKILL)
        attachment.child.waitUntilExit()
      }
    }
    try fixture.awaitLiveOutput(ready, file: "drain-output")
    try #require(kill(attachment.child.processIdentifier, SIGSTOP) == 0)
    try fixture.releaseLogGate("out-old")
    try fixture.releaseLogGate("err-old")
    try fixture.releaseLogGate("finish:43")
    let waited = try fixture.result(fixture.launch(["wait", "db"], capture: "wait-"))
    try #require(waited.status == 43, Comment(rawValue: waited.error))
    if replaced {
      try fixture.succeeds(["up", "-d", "--force-recreate", "db"])
      let running = try fixture.invoke(["ps", "--status", "running", "-q", "db"])
      try #require(running.status == 0 && running.output == "lifecycle-db-1\n")
    } else {
      try fixture.succeeds(["rm", "--force", "db"])
      let remaining = try fixture.invoke(["ps", "-a", "-q", "db"])
      try #require(remaining.status == 0 && remaining.output.isEmpty)
    }
    try #require(kill(attachment.child.processIdentifier, SIGCONT) == 0)
    let result = try fixture.result(attachment, timeout: .seconds(10))
    #expect(result.status == 43, Comment(rawValue: result.error))
    var output = result.output[...]
    while output.hasPrefix(ready) { output.removeFirst(ready.count) }
    #expect(output == "old output\nafter\n")
    #expect(result.error == "old diagnostic")
  }

  @Test func logsFollowWaitsForTheSupervisorToPublishANewStart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    defer { try? fixture.succeeds(["down"]) }
    let gate = fixture.directory.appendingPathComponent("observer-release")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let release = try FileHandle(forUpdating: gate)
    defer { try? release.close() }
    try Data("short start\n".utf8).write(
      to: fixture.directory.appendingPathComponent("logging-output"))
    let follower = try fixture.launch(["logs", "-f", "--no-log-prefix", "db"], capture: "follow-")
    defer {
      if follower.child.isRunning {
        kill(follower.child.processIdentifier, SIGKILL)
        follower.child.waitUntilExit()
      }
    }
    let seen = "inventory \(follower.child.processIdentifier)"
    _ = try fixture.waitForAction(prefix: seen + " created")
    let start = try fixture.launch(["start", "db"])
    defer { try? release.write(contentsOf: Data("go\n".utf8)) }
    _ = try fixture.waitForAction(prefix: "observer waiting")
    _ = try fixture.waitForAction(prefix: seen + " started")
    let exited = follower.finished.wait(timeout: .now() + .milliseconds(300)) == .success
    try release.write(contentsOf: Data("go\n".utf8))
    try #require(try fixture.result(start).status == 0)
    try #require(!exited)
    let result = try fixture.result(follower, timeout: .seconds(8))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "short start\n")
  }

  @Test func timedFollowExpiresWhileTheSupervisorIsPublishingAStart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    defer { try? fixture.succeeds(["down"]) }
    let gate = fixture.directory.appendingPathComponent("observer-release")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let release = try FileHandle(forUpdating: gate)
    defer { try? release.close() }
    try Data("short start\n".utf8).write(
      to: fixture.directory.appendingPathComponent("logging-output"))
    let start = try fixture.launch(["start", "db"])
    defer { try? release.write(contentsOf: Data("go\n".utf8)) }
    _ = try fixture.waitForAction(prefix: "observer waiting")

    let until = Int(Date().timeIntervalSince1970) + 3
    let follower = try fixture.launch(
      ["logs", "--follow", "--until", String(until), "db"], capture: "follow-")
    let result = try fixture.result(follower, timeout: .seconds(6))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.isEmpty && result.error.isEmpty)
    #expect(Date().timeIntervalSince1970 >= Double(until))

    try release.write(contentsOf: Data("go\n".utf8))
    try #require(try fixture.result(start).status == 0)
    try fixture.succeeds(["wait", "db"])
    let replay = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(replay.status == 0 && replay.output == "short start\n")
  }

  @Test(arguments: [
    "remove", "replace", "retry", "recreate", "recreate-running", "create-later", "create-failed",
  ])
  func followingLogsTracksTheLifetimeOfAReplica(_ change: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let running = change == "recreate-running" || change == "create-later"
    try fixture.exitOnStart()
    if running {
      try Data().write(to: fixture.directory.appendingPathComponent("hold-first-start"))
    }
    try fixture.succeeds(["up", "-d", "db"])
    if !running { try #require(try fixture.invoke(["wait", "db"]).status == 37) }
    let follower = try fixture.launch(["logs", "-f", "--no-log-prefix", "db"], capture: "follow-")
    defer {
      if follower.child.isRunning {
        kill(follower.child.processIdentifier, SIGKILL)
        follower.child.waitUntilExit()
      }
      try? fixture.succeeds(["down"])
    }
    try #require(fixture.waitForOutput("second\n", file: "follow-output"))
    let record = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json")
    var expected = "first\nsecond\n"
    switch change {
    case "remove":
      try FileManager.default.removeItem(at: record)
    case "replace":
      try fixture.putForeignContainer(id: "lifecycle-db-1")
    case "retry":
      let reject = fixture.directory.appendingPathComponent("reject-start")
      try Data().write(to: reject)
      try #require(try fixture.invoke(["start", "db"]).status == 29)
      try FileManager.default.removeItem(at: reject)
      try Data("retried\n".utf8).write(
        to: fixture.directory.appendingPathComponent("logging-output"))
      try fixture.succeeds(["start", "db"])
      expected += "retried\n"
    default:
      _ = try fixture.takeActions()
      try Data("recreated\n".utf8).write(
        to: fixture.directory.appendingPathComponent("logging-output"))
      let gate = fixture.directory.appendingPathComponent("create-release")
      try #require(mkfifo(gate.path, 0o600) == 0)
      let release = try FileHandle(forUpdating: gate)
      defer { try? release.close() }
      let command = change == "create-later" ? ["create"] : ["up", "-d"]
      let up = try fixture.launch(command + ["--force-recreate", "db"])
      _ = try fixture.waitForAction(prefix: "create lifecycle-db-1")
      let exited = follower.finished.wait(timeout: .now() + .milliseconds(500)) == .success
      let fail = change == "create-failed"
      try release.write(contentsOf: Data((fail ? "fail\n" : "go\n").utf8))
      let created = try fixture.result(up)
      try #require((created.status != 0) == fail, Comment(rawValue: created.error))
      if exited {
        let diagnostic = try String(contentsOf: follower.diagnostics, encoding: .utf8)
        Issue.record(
          "follower exited during creation with status \(follower.child.terminationStatus): \(diagnostic)"
        )
        return
      }
      if change == "create-later" {
        try #require(follower.finished.wait(timeout: .now() + .milliseconds(500)) == .timedOut)
        try fixture.succeeds(["start", "db"])
      }
      if !fail { expected += "recreated\n" }
    }
    let result = try fixture.result(follower, timeout: .seconds(8))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == expected)
  }

  @Test func pauseScopesReplicasAndResumesThemBeforeStopping() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "--scale", "web=2"])
    _ = try fixture.takeActions()
    let preview = try fixture.invoke(["--dry-run", "pause", "web"])
    #expect(preview.status == 0 && preview.error.contains("pause lifecycle-web-2"))
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["pause", "web"])
    let paused = try fixture.invoke(["ps", "--status", "paused", "-q"])
    #expect(paused.output.split(separator: "\n") == ["lifecycle-web-1", "lifecycle-web-2"])
    let running = try fixture.invoke(["ps", "--status", "running", "-q"])
    #expect(running.output.trimmingCharacters(in: .whitespacesAndNewlines) == "lifecycle-db-1")
    let denied = try fixture.invoke(["exec", "-T", "web", "true"])
    #expect(denied.status != 0 && denied.error.contains("paused"))
    _ = try fixture.takeActions()
    try fixture.succeeds(["pause", "web"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["-p", "lifecycle", "unpause", "web"])
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
    try fixture.succeeds(["pause", "db"])
    _ = try fixture.takeActions()
    try fixture.succeeds(["stop", "db"])
    let actions = try fixture.takeActions()
    #expect(actions.suffix(2) == ["kill CONT lifecycle-db-1", "stop lifecycle-db-1"])
    try fixture.succeeds(["down"])
  }

  @Test func pauseFailureResumesTheInterruptedStart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "db"])
    try Data().write(to: fixture.directory.appendingPathComponent("reject-freeze"))
    let result = try fixture.invoke(["pause", "db"])
    #expect(result.status != 0)
    #expect(try fixture.takeActions().last == "kill CONT lifecycle-db-1")
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [false, true])
  func createRecordsOnlyActiveOptionalDependencies(_ enabled: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, profiles: [data]}
        web:
          image: alpine:web
          network_mode: none
          depends_on:
            db: {condition: service_started, restart: true, required: false}
      """)
    let profile = enabled ? ["--profile", "data"] : []
    try fixture.succeeds(profile + ["create", "web"])
    let web = try fixture.record("lifecycle-web-1")
    let label = try #require(web["configuration"]["labels"][Label.dependencies].string)
    #expect(label == (enabled ? "db:service_started:true" : ""))
    let expected = enabled ? ["lifecycle-db-1", "lifecycle-web-1"] : ["lifecycle-web-1"]
    #expect(try fixture.containerIDs() == expected)
  }

  @Test(arguments: [
    ["up", "--no-start", "--no-deps", "web"],
    ["up", "--no-start", "--no-deps", "web", "db"],
    ["up", "--no-start", "--no-deps"],
    ["scale", "--no-deps", "web=1"],
    ["run", "-d", "-T", "--no-deps", "--name", "lifecycle-web-1", "web"],
  ])
  func noDepsRecordsOnlyDependenciesInTheExplicitSelection(_ arguments: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, profiles: [data]}
        cache: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on:
            cache: {condition: service_started}
            db: {condition: service_started, restart: true, required: false}
      """)
    try fixture.succeeds(["--profile", "data"] + arguments)
    let labels = try fixture.record("lifecycle-web-1")["configuration"]["labels"]
    let ids = try fixture.containerIDs()
    if arguments.last == "--no-deps" {
      #expect(ids == ["lifecycle-cache-1", "lifecycle-db-1", "lifecycle-web-1"])
      #expect(labels[Label.dependencies] == "cache:service_started:false,db:service_started:true")
    } else if arguments.last == "db" {
      #expect(ids == ["lifecycle-db-1", "lifecycle-web-1"])
      #expect(labels[Label.dependencies] == "db:service_started:true")
    } else {
      #expect(ids == ["lifecycle-web-1"])
      #expect(labels[Label.dependencies] == "")
    }
  }

  @Test func manualJobResolvesEnvironmentOnlyForItsDependencyClosure() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try "JOB_VALUE=from-job-file\n".write(
      to: fixture.directory.appendingPathComponent("prep.env"), atomically: true, encoding: .utf8)
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        unrelated: {image: 'alpine:db', network_mode: none, env_file: missing.env}
      jobs:
        setup:
          image: alpine:db
          network_mode: none
          env_file: prep.env
          depends_on: [db]
          triggers: {manual: true}
        deploy:
          image: alpine:web
          network_mode: none
          depends_on:
            setup: {condition: service_completed_successfully}
          triggers: {manual: true}
      """)
    let preview = try fixture.invoke(["--dry-run", "run", "--rm", "-T", "deploy"])
    #expect(preview.status == 0, Comment(rawValue: preview.error))
    let starts = preview.error.split(whereSeparator: \.isNewline).filter {
      $0.hasPrefix("[dry-run] container start ")
    }
    #expect(
      starts == [
        "[dry-run] container start lifecycle-db-1",
        "[dry-run] container start lifecycle-setup-1",
      ])
    #expect(!preview.error.contains("lifecycle-unrelated"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func manualJobSkipsOptionalDependenciesWithDisabledProfiles() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      jobs:
        setup:
          image: alpine:db
          network_mode: none
          profiles: [prepare]
          env_file: prep.env
          triggers: {manual: true}
        check:
          image: alpine:db
          network_mode: none
          profiles: [release]
          depends_on:
            setup: {condition: service_completed_successfully, required: false}
          triggers: {manual: true}
        deploy:
          image: alpine:web
          network_mode: none
          profiles: [release]
          depends_on:
            check: {condition: service_completed_successfully}
          triggers: {manual: true}
      """)
    let arguments = ["--dry-run", "run", "--rm", "-T", "deploy"]
    let preview = try fixture.invoke(arguments)
    #expect(preview.status == 0, Comment(rawValue: preview.error))
    #expect(preview.error.contains("[dry-run] container start lifecycle-check-1"))
    #expect(preview.error.contains("[dry-run] container run lifecycle-deploy-run-"))

    let enabled = ["--profile", "prepare"] + arguments
    let missing = try fixture.invoke(enabled)
    #expect(missing.status != 0 && missing.error.contains("prep.env"))
    try "JOB_VALUE=ready\n".write(
      to: fixture.directory.appendingPathComponent("prep.env"), atomically: true, encoding: .utf8)
    let inactive = try fixture.invoke(arguments)
    #expect(inactive.status == 0 && !inactive.error.contains("lifecycle-setup-1"))

    for configured in [
      try fixture.invoke(enabled),
      try fixture.invoke(arguments, environment: ["COMPOSE_PROFILES": "prepare"]),
    ] {
      #expect(configured.status == 0, Comment(rawValue: configured.error))
      let starts = configured.error.split(whereSeparator: \.isNewline).filter {
        $0.hasPrefix("[dry-run] container start ")
      }
      #expect(
        starts == [
          "[dry-run] container start lifecycle-setup-1",
          "[dry-run] container start lifecycle-check-1",
        ])
    }
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func manualJobRejectsRequiredDependenciesWithDisabledProfiles() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      jobs:
        setup:
          image: alpine:db
          network_mode: none
          profiles: [prepare]
          triggers: {manual: true}
        deploy:
          image: alpine:web
          network_mode: none
          profiles: [release]
          depends_on:
            setup: {condition: service_completed_successfully}
          triggers: {manual: true}
      """)
    let arguments = ["--dry-run", "run", "--rm", "-T", "deploy"]
    let denied = try fixture.invoke(arguments)
    #expect(denied.status != 0, Comment(rawValue: denied.error))
    #expect(denied.error.contains("job deploy depends on disabled job setup"))

    let enabled = try fixture.invoke(["--profile", "prepare"] + arguments)
    #expect(enabled.status == 0, Comment(rawValue: enabled.error))
    #expect(enabled.error.contains("[dry-run] container start lifecycle-setup-1"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func manualJobSkipsDisabledOptionalAutomatedDependencies() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      jobs:
        rotate:
          image: alpine:db
          network_mode: none
          profiles: [rotate]
          triggers: {manual: false, schedule: ["0 0 31 2 *"]}
        deploy:
          image: alpine:web
          network_mode: none
          depends_on:
            rotate: {condition: service_completed_successfully, required: false}
          triggers: {manual: true}
      """)
    let arguments = ["--dry-run", "run", "--rm", "-T", "deploy"]
    let preview = try fixture.invoke(arguments)
    #expect(preview.status == 0, Comment(rawValue: preview.error))
    #expect(preview.error.contains("[dry-run] container run lifecycle-deploy-run-"))
    #expect(!preview.error.contains("lifecycle-rotate-1"))

    let named = try fixture.invoke([
      "--dry-run", "run", "--rm", "-T", "--name", "chosen-job", "deploy",
    ])
    #expect(named.status == 0, Comment(rawValue: named.error))
    #expect(named.error == "[dry-run] container run chosen-job\n")

    let denied = try fixture.invoke(["--profile", "rotate"] + arguments)
    #expect(denied.status != 0 && denied.error.contains("job rotate sets manual: false"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func manualJobCannotActivateAnAutomatedOnlyDependency() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      jobs:
        rotate:
          image: alpine:db
          network_mode: none
          triggers: {manual: false, schedule: ["0 0 31 2 *"]}
        deploy:
          image: alpine:web
          network_mode: none
          depends_on:
            rotate: {condition: service_completed_successfully}
          triggers: {manual: true}
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "deploy"])
    #expect(result.status != 0 && result.error.contains("job rotate sets manual: false"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: ["up", "create"])
  func serviceSelectionRegistersActiveSchedules(_ command: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        unrelated: {image: 'alpine:web', network_mode: none}
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    let result = try fixture.invoke((command == "up" ? [command, "-d"] : [command]) + ["db"])
    #expect(result.status == 0 && result.error.contains("Scheduled job backup"))
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
    try fixture.succeeds(["down", "db"])
    let preview = try fixture.invoke(["--dry-run", "down"])
    #expect(preview.error.contains("remove schedule for job backup"))
  }

  @Test func startReportsAnUnsuccessfulScheduledJobPrerequisite() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
      jobs:
        backup:
          image: alpine:web
          network_mode: none
          depends_on:
            db: {condition: service_completed_successfully}
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    try fixture.succeeds(["create"])
    try fixture.exitOnStart()
    let result = try fixture.invoke(["start", "db"])
    #expect(result.status == 37 && result.error.contains("service db exited with status 37"))
    let ps = try fixture.invoke(["ps", "-a", "--format", "json", "db"])
    #expect(try Value.parseJSON(ps.output)["ExitCode"].int == 37)
  }

  @Test(arguments: [false, true], [Int32(0), Int32(19)])
  func scheduledJobCompletionDependencies(scheduledPrerequisite: Bool, code: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    let trigger =
      scheduledPrerequisite ? "manual: false, schedule: [\"\(schedule)\"]" : "manual: true"
    try fixture.writeProject(
      """
      jobs:
        zprepare:
          image: alpine:db
          network_mode: none
          triggers: {\(trigger)}
        backup:
          image: alpine:db
          network_mode: none
          depends_on:
            zprepare: {condition: service_completed_successfully}
          triggers: {schedule: ["\(schedule)"]}
      """)
    if scheduledPrerequisite {
      let denied = try fixture.invoke(["run", "-T", "backup"])
      #expect(denied.status != 0 && denied.error.contains("job zprepare sets manual: false"))
      #expect(try fixture.takeActions().isEmpty)
    } else {
      try Data().write(to: fixture.directory.appendingPathComponent("hold-job-start"))
    }
    try "\(code) 0\n".write(
      to: fixture.directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)
    try fixture.recoverSchedules(missedFire)
    let finish = code == 0 ? "delete lifecycle-backup-job-" : "start lifecycle-zprepare-job-"
    let actions = try fixture.waitForAction(prefix: finish)
    if code == 0 {
      try #require(actions.count == 6)
      #expect(
        actions.map { String($0.prefix(while: { $0 != " " })) }
          == ["create", "start", "delete", "create", "start", "delete"])
      #expect(actions[2].hasPrefix("delete lifecycle-zprepare-job-"))
      #expect(actions[3].hasPrefix("create lifecycle-backup-job-"))
    } else {
      let status = try fixture.waitForScheduledJob(service: "zprepare") { $0["ExitCode"] == 19 }
      #expect(status["ExitCode"] == 19)
      #expect(try fixture.takeActions().allSatisfy { !$0.contains("lifecycle-backup-job-") })
      #expect(try fixture.containerIDs().allSatisfy { !$0.contains("lifecycle-backup-job-") })
    }
    try fixture.succeeds(["down"])
    #expect(try fixture.containerIDs().isEmpty)
  }

  @Test(arguments: [0, 19])
  func waitTracksAPrerequisiteOwnedByAScheduledJob(_ code: Int) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let root = fixture.scheduledJobID
    let prerequisite = "lifecycle-zprepare-job-" + digest("lifecycle\0backup\0zprepare").prefix(12)
    defer {
      try? fixture.releaseDetachedRun(prerequisite, code: code)
      try? fixture.releaseDetachedRun(root, code: 0)
      try? fixture.succeeds(["down"])
    }
    try Data().write(to: fixture.directory.appendingPathComponent("one-off-health-fixture"))
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        zprepare:
          image: alpine:db
          network_mode: none
          triggers: {manual: true}
        backup:
          image: alpine:db
          network_mode: none
          depends_on:
            zprepare: {condition: service_completed_successfully}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.recoverSchedules(missedFire)
    let running = try fixture.waitForOneOff(prerequisite) { $0["State"] == "running" }
    try #require(running["State"] == "running")
    let started = try fixture.record(prerequisite)
    let labels = started["configuration"]["labels"]
    try #require(labels[Label.scheduleOwner] == "backup")
    let runID = try #require(labels[Label.runID].string)

    let waiter = try fixture.launch(
      ["-p", "lifecycle", "wait", "zprepare"], environment: ["COMPOSE_TEST_ATTACHED_WAIT": "1"])
    defer {
      if waiter.child.isRunning {
        _ = try? fixture.result(waiter, timeout: .seconds(2))
      }
    }
    try #require(
      fixture.waitForOutput(
        "inventory\ninventory\n", file: "attached-wait-inventory", timeout: .seconds(5)))
    try #require(waiter.child.isRunning)
    try fixture.releaseDetachedRun(prerequisite, code: code)
    let waited = try fixture.result(waiter, timeout: .seconds(8))
    #expect(waited.status == Int32(code), Comment(rawValue: waited.output + waited.error))
    #expect(waited.output == "container \"\(prerequisite)\" exited with status code \(code)\n")

    let attempts = ["create \(prerequisite)", "start \(prerequisite)"]
    if code == 0 {
      let running = try fixture.waitForOneOff(root) { $0["State"] == "running" }
      try #require(running["State"] == "running")
      #expect(try fixture.containerIDs() == [root])
      try fixture.releaseDetachedRun(root, code: 0)
      #expect(try fixture.waitForOneOff(root) { $0.isNull }.isNull)
      #expect(
        try fixture.takeActions() == attempts + [
          "delete \(prerequisite)", "create \(root)", "start \(root)", "delete \(root)",
        ])
    } else {
      let result = fixture.backupRegistration.deletingPathExtension().appendingPathExtension(
        "result")
      let relative = String(result.path.dropFirst(fixture.directory.path.count + 1))
      try #require(fixture.waitForOutput("\"started\":false", file: relative, timeout: .seconds(8)))
      let retained = try fixture.waitForOneOff(prerequisite) { $0["ExitCode"].int == code }
      #expect(retained["State"] == "exited" && retained["ExitCode"].int == code)
      let stopped = try fixture.record(prerequisite)
      #expect(stopped["configuration"]["labels"][Label.runID].string == runID)
      #expect(stopped["status"]["startedDate"] == started["status"]["startedDate"])
      #expect(try fixture.containerIDs() == [prerequisite])
      #expect(try fixture.takeActions() == attempts)
    }
  }

  @Test func manualJobDependencyCyclesFailBeforeConvergence() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      jobs:
        prepare:
          image: alpine:db
          depends_on: [backup]
          triggers: {manual: true}
        backup:
          image: alpine:db
          depends_on: [prepare]
          triggers: {manual: true}
      """)
    let result = try fixture.invoke(["run", "-T", "backup"])
    #expect(result.status != 0)
    #expect(result.error.contains("backup -> prepare -> backup"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func scheduledJobDependencyCyclesFailBeforeConvergence() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      jobs:
        prepare:
          image: alpine:db
          depends_on: [backup]
          triggers: {manual: true}
        backup:
          image: alpine:db
          depends_on: [prepare]
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    let result = try fixture.invoke(["up", "-d"])
    #expect(result.status != 0 && result.error.contains("backup -> prepare -> backup"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func scheduledJobsRegisterOnceAndStopOnProjectDown() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let yaml = """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          command: [echo, run]
          triggers:
            manual: false
            schedule: ["0 0 31 2 *"]
      """
    try fixture.writeProject(yaml)
    let denied = try fixture.invoke(["run", "backup"])
    #expect(denied.status != 0 && denied.error.contains("manual: false"))
    let preview = try fixture.invoke(["--dry-run", "up", "-d"])
    #expect(preview.status == 0 && preview.error.contains("[dry-run] schedule job backup"))
    try fixture.succeeds(["create"])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.containerIDs().isEmpty)
    try fixture.writeProject(yaml.replacingOccurrences(of: "echo, run", with: "echo, changed"))
    let changed = try fixture.invoke(["up", "-d"])
    #expect(changed.status != 0 && changed.error.contains("down"))
    try fixture.succeeds(["--dry-run", "down"])
    #expect(try fixture.invoke(["up", "-d"]).status != 0)
    try fixture.succeeds(["-p", "lifecycle", "down"])
    try fixture.succeeds(["up", "--no-start"])
    try fixture.succeeds(["down"])
    try fixture.succeeds(["down"])
  }

  @Test func inactiveScheduledJobStillRejectsChangesUntilDown() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let yaml = """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          command: [echo, original]
          triggers: {schedule: ["0 0 31 2 *"]}
      """
    try fixture.writeProject(yaml)
    try fixture.leaveInactiveBackupSchedule()

    try fixture.writeProject(yaml.replacingOccurrences(of: "original", with: "changed"))
    let changed = try fixture.invoke(["create"])
    #expect(changed.status != 0 && changed.error.contains("Run down"))

    try fixture.writeProject(yaml)
    try fixture.succeeds(["create"])
    try fixture.succeeds(["down"])
    try fixture.writeProject(yaml.replacingOccurrences(of: "original", with: "changed"))
    try fixture.succeeds(["create"])
  }

  @Test func scheduledJobUsesDockerConfigFromRegistration() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          triggers: {schedule: ["\(schedule)"]}
      """)
    let custom = fixture.directory.appendingPathComponent("docker-custom", isDirectory: true)
    try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
    try
      #"{"proxies":{"unix:///fixture.invalid/docker.sock":{"httpProxy":"http://selected.invalid"}}}"#
      .write(to: custom.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    try "0 0\n".write(
      to: fixture.directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)

    try fixture.recoverSchedules(
      missedFire,
      environment: [
        "DOCKER_CONFIG": "docker-custom", "DOCKER_HOST": "unix:///fixture.invalid/docker.sock",
      ])
    let actions = try fixture.waitForAction(prefix: "start \(fixture.scheduledJobID)")
    #expect(actions.contains("scheduled proxy http://selected.invalid"))
  }

  @Test func scheduledJobFirePublishesDeclaredPorts() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer {
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: bridge
          ports:
            - "127.0.0.1:41873:8080"
            - {host_ip: 127.0.0.1, published: "41873-41973", target: 8081}
            - {host_ip: 127.0.0.1, target: 8082}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try """
    {"id":"other-task","configuration":{
      "publishedPorts":[{"hostAddress":"127.0.0.1","hostPort":41874,"proto":"tcp"}]
    },"status":{"state":"running"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/other-task.json"),
      atomically: true, encoding: .utf8)
    try "0 0\n".write(
      to: fixture.directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)

    try fixture.recoverSchedules(missedFire)
    let id = fixture.scheduledJobID
    _ = try fixture.waitForAction(prefix: "delete \(id)")
    let publications = try fixture.publications(for: id)
    try #require(publications.count == 3)
    #expect(publications.contains("127.0.0.1:41873:8080/tcp"))
    func hostPort(for target: UInt16) throws -> UInt16 {
      let prefix = "127.0.0.1:"
      let suffix = ":\(target)/tcp"
      let binding = try #require(
        publications.first { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) })
      return try #require(UInt16(binding.dropFirst(prefix.count).dropLast(suffix.count)))
    }
    let ranged = try hostPort(for: 8081)
    let automatic = try hostPort(for: 8082)
    #expect((41875...41973).contains(ranged))
    #expect(automatic > 0 && ![41873, 41874, ranged].contains(automatic))
  }

  @Test(arguments: [true, false], [true, false])
  func scheduledJobUsesDeclaredStreams(tty: Bool, input: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer {
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          tty: \(tty)
          stdin_open: \(input)
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: fixture.directory.appendingPathComponent("trace-job-stdio"))
    try "0 0\n".write(
      to: fixture.directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)

    try fixture.recoverSchedules(missedFire)
    let id = fixture.scheduledJobID
    let actions = try fixture.waitForAction(prefix: "delete \(id)")
    #expect(
      actions.filter { $0.hasPrefix("create-stdio \(id)") } == [
        "create-stdio \(id)" + (tty ? " --tty" : "")
      ])
    let flags = input ? "--attach --interactive" : "--attach"
    #expect(actions.filter { $0.hasPrefix("start-stdio ") } == ["start-stdio \(flags) \(id)"])
    let source = !input ? "closed" : tty ? "terminal" : "pipe"
    #expect(actions.contains("start-input \(source)"))
  }

  @Test func invalidScheduledJobPortFailsBeforeConvergence() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          ports: ["127.0.0.1:41873:8080"]
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains("ports cannot be published with network_mode: none"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: ["web", "backup", "scheduled"])
  func oneOffRunPublishesOnlyRequestedPorts(_ target: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: bridge
          ports: ["127.0.0.1:41873:8080"]
      jobs:
        backup:
          image: alpine:db
          network_mode: bridge
          ports: ["127.0.0.1:41873:8080"]
          triggers: {manual: true}
        scheduled:
          image: alpine:db
          network_mode: bridge
          ports: ["127.0.0.1:41873:8080"]
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    let override = ["--publish", "127.0.0.1:41874:8081"]
    for (name, options, publications) in [
      ("ports-default", [], []),
      ("ports-disabled", ["--service-ports=false"], []),
      ("ports-declared", ["--service-ports"], ["127.0.0.1:41873:8080/tcp"]),
      ("ports-override", override, ["127.0.0.1:41874:8081/tcp"]),
    ] {
      let result = try fixture.invoke(["run", "--rm", "-T", "--name", name] + options + [target])
      try #require(result.status == 37, Comment(rawValue: result.error))
      #expect(try fixture.publications(for: name) == publications)
    }
    _ = try fixture.takeActions()
    let rejected = try fixture.invoke(["run", "--service-ports"] + override + [target])
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("--service-ports and --publish"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: [true, false])
  func scheduledJobHealthFollowsTheRun(overridesImage: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    let gate = fixture.directory.appendingPathComponent("probe-gate")
    defer {
      closeFixturePipe(gate)
      try? fixture.releaseDetachedRun(id, code: 0)
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    let test = overridesImage ? "test: [CMD, one-off-probe], " : ""
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {\(test)interval: 100ms, timeout: 20s, retries: 1}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.putImageHealthcheck(
      overridesImage ? ["CMD", "failing-probe"] : ["CMD", "one-off-probe"])
    try Data().write(to: fixture.directory.appendingPathComponent("one-off-health-fixture"))
    try #require(mkfifo(gate.path, 0o600) == 0)
    let phase = fixture.directory.appendingPathComponent("one-off-probe-phase")
    try "initial".write(to: phase, atomically: true, encoding: .utf8)
    try fixture.recoverSchedules(missedFire)

    let pid = try fixture.checkOneOffHealthTransitions(id)
    try fixture.releaseDetachedRun(id, code: 19)
    let stopped = try fixture.waitForOneOff(id) {
      $0["State"] == "exited" && $0["ExitCode"] == 19 && kill(pid, 0) == -1 && errno == ESRCH
    }
    #expect(stopped["State"] == "exited" && stopped["ExitCode"] == 19 && stopped["Health"] == "")
    let probeStatus = kill(pid, 0)
    let probeError = errno
    #expect(probeStatus == -1 && probeError == ESRCH, "scheduled probe PID \(pid) is still alive")
  }

  @Test func scheduledJobCancelsProbeWhenHealthLeaseIsReplaced() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    let gate = fixture.directory.appendingPathComponent("probe-gate")
    defer {
      closeFixturePipe(gate)
      try? fixture.releaseDetachedRun(id, code: 19)
      try? fixture.succeeds(["down"])
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, one-off-probe], interval: 100ms, timeout: 20s, retries: 1}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.putImageHealthcheck(["CMD", "one-off-probe"])
    try Data().write(to: fixture.directory.appendingPathComponent("one-off-health-fixture"))
    try #require(mkfifo(gate.path, 0o600) == 0)
    let phase = fixture.directory.appendingPathComponent("one-off-probe-phase")
    try "initial".write(to: phase, atomically: true, encoding: .utf8)
    try fixture.recoverSchedules(missedFire)
    let pid = try fixture.checkOneOffHealthTransitions(id)
    let lease = try fixture.scheduledHealthFile().deletingLastPathComponent()
      .appendingPathComponent("health-monitor")
    try Data(contentsOf: lease).write(to: lease, options: .atomic)

    let row = try fixture.waitForOneOff(id) {
      $0["State"] == "running" && $0["Health"] == "" && kill(pid, 0) == -1 && errno == ESRCH
    }
    #expect(row["State"] == "running" && row["Health"] == "")
    let probeStatus = kill(pid, 0)
    let probeError = errno
    #expect(probeStatus == -1 && probeError == ESRCH)
  }

  @Test func scheduledJobClearsHealthWhileAppleStillReportsRunning() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    let delay = fixture.directory.appendingPathComponent("delay-detached-stop")
    let finish = fixture.directory.appendingPathComponent("finish-detached-stop")
    defer {
      try? FileManager.default.removeItem(at: delay)
      try? Data().write(to: finish)
      _ = try? fixture.invoke(["down"])
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 100ms}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: fixture.directory.appendingPathComponent("one-off-health-fixture"))
    try Data().write(to: fixture.directory.appendingPathComponent("wait-log-ready"))
    try fixture.recoverSchedules(missedFire)
    let healthy = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(healthy["State"] == "running" && healthy["Health"] == "healthy")
    try Data().write(to: delay)
    try fixture.releaseDetachedRun(id, code: 19)

    _ = try fixture.waitForAction(prefix: "detached runtime reports running")
    let stale = try fixture.waitForOneOff(id) { $0["Health"] == "" }
    #expect(stale["State"] == "running" && stale["Health"] == "")

    try Data().write(to: finish)
    let stopped = try fixture.waitForOneOff(id) { $0["ExitCode"] == 19 }
    #expect(stopped["State"] == "exited" && stopped["ExitCode"] == 19)
  }

  @Test(arguments: [
    "attachment exit", "inventory before probe", "inventory after probe", "inventory after healthy",
  ])
  func scheduledJobSettlesStaleHealth(_ scenario: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let backup = fixture.scheduledJobID
    let holdPeers = fixture.directory.appendingPathComponent("scheduled-health-peers-held")
    let rejectInventory = fixture.directory.appendingPathComponent(
      "reject-scheduled-health-inventory")
    let delayStop = fixture.directory.appendingPathComponent("delay-detached-stop")
    let finishStop = fixture.directory.appendingPathComponent("finish-detached-stop")
    let probeGate = fixture.directory.appendingPathComponent("probe-gate")
    defer {
      closeFixturePipe(probeGate)
      try? manager.removeItem(at: rejectInventory)
      try? manager.removeItem(at: delayStop)
      try? Data().write(to: finishStop)
      try? fixture.releaseDetachedRun(backup, code: 19)
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }

    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 100ms, start_period: 30s, start_interval: 100ms}
          triggers: {schedule: ["\(schedule)"]}
        consume:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy}
          triggers: {schedule: ["\(schedule)"]}
        fallback:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy, required: false}
            consume: {condition: service_completed_successfully, required: false}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: holdPeers)
    for name in ["one-off-health-fixture", "trace-scheduled-health"] {
      try Data().write(to: fixture.directory.appendingPathComponent(name))
    }
    let gateProbe = scenario == "inventory before probe" || scenario == "inventory after probe"
    let ready = fixture.directory.appendingPathComponent("wait-log-ready")
    if gateProbe {
      try #require(mkfifo(probeGate.path, 0o600) == 0)
    } else {
      try Data().write(to: ready)
    }

    try fixture.recoverSchedules(missedFire)
    let initialHealth: Value = gateProbe ? "starting" : "healthy"
    let initial = try fixture.waitForOneOff(backup) { $0["Health"] == initialHealth }
    try #require(initial["State"] == "running" && initial["Health"] == initialHealth)
    if gateProbe {
      _ = try fixture.waitForAction(prefix: "scheduled backup probe waiting")
      if scenario == "inventory after probe" { try Data().write(to: ready) }
    }

    if scenario == "attachment exit" {
      try Data().write(to: delayStop)
      try fixture.releaseDetachedRun(backup, code: 19)
    } else {
      try Data().write(to: rejectInventory)
      if gateProbe { try fixture.writeGate("continue", to: probeGate) }
    }
    _ = try fixture.waitForAction(prefix: "reject scheduled backup inventory")
    try manager.removeItem(at: holdPeers)

    let actions = try fixture.waitForAction(prefix: "start lifecycle-fallback-job-")
    #expect(!actions.contains { $0.hasPrefix("create lifecycle-consume-job-") })
    if scenario == "inventory after probe" {
      let accepted = try #require(actions.firstIndex(of: "scheduled backup probe accepted"))
      let fallback = try #require(
        actions.firstIndex { $0.hasPrefix("create lifecycle-fallback-job-") })
      #expect(accepted < fallback)
    }
    let settled = try fixture.waitForOneOff(backup) {
      $0["State"] == "running" && $0["Health"] == ""
    }
    #expect(settled["State"] == "running" && settled["Health"] == "")
  }

  @Test(arguments: [
    "inventory before probe", "inventory after probe", "inventory after healthy",
    "failed probe after healthy",
  ])
  func scheduledJobRecoversAfterOneInventoryFailure(_ scenario: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let backup = fixture.scheduledJobID
    let holdPeers = fixture.directory.appendingPathComponent("scheduled-health-peers-held")
    let reject = fixture.directory.appendingPathComponent("reject-next-scheduled-health-inventory")
    let verify = fixture.directory.appendingPathComponent("hold-next-scheduled-health-inventory")
    let probeGate = fixture.directory.appendingPathComponent("probe-gate")
    defer {
      try? manager.removeItem(at: reject)
      try? manager.removeItem(at: verify)
      closeFixturePipe(probeGate)
      try? fixture.releaseDetachedRun(backup, code: 19)
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }

    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, scheduled-recovery-probe], interval: 100ms, timeout: 20s, retries: 1, start_period: 1h, start_interval: 100ms}
          triggers: {schedule: ["\(schedule)"]}
        consume:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy}
          triggers: {schedule: ["\(schedule)"]}
        fallback:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy, required: false}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: holdPeers)
    for name in ["one-off-health-fixture", "trace-scheduled-health-recovery"] {
      try Data().write(to: fixture.directory.appendingPathComponent(name))
    }
    try #require(mkfifo(probeGate.path, 0o600) == 0)
    try fixture.recoverSchedules(missedFire)

    func withReconciliationHeld(_ body: () throws -> Void) throws {
      let lock = open(fixture.projectMutationLock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
      try #require(lock >= 0)
      defer { close(lock) }
      try #require(flock(lock, LOCK_EX) == 0)
      try body()
    }

    func requirePendingHealth() throws {
      let row = try fixture.waitForOneOff(backup) { $0["State"] == "running" }
      try #require(
        row["State"] == "running" && (row["Health"] == "" || row["Health"] == "starting"))
    }

    _ = try fixture.waitForAction(prefix: "scheduled recovery probe 1 waiting")
    let start = try fixture.record(backup)["status"]["startedDate"]
    try #require(start.string != nil)
    let failsAfterRecovery = scenario == "failed probe after healthy"
    let hadHealthySample = scenario == "inventory after healthy" || failsAfterRecovery
    if hadHealthySample {
      try fixture.writeGate("healthy", to: probeGate)
      let healthy = try fixture.waitForOneOff(backup) { $0["Health"] == "healthy" }
      try #require(healthy["State"] == "running" && healthy["Health"] == "healthy")
      _ = try fixture.waitForAction(prefix: "scheduled recovery probe 2 waiting")
    }

    let recoveryProbe = hadHealthySample ? 3 : 2
    let rejected = "reject scheduled backup inventory once"
    let recoveryWaiting = "scheduled recovery probe \(recoveryProbe) waiting"
    try withReconciliationHeld {
      try Data().write(to: reject)
      try fixture.writeGate(
        scenario == "inventory before probe" ? "pending" : "healthy", to: probeGate)
      _ = try fixture.waitForAction(prefix: rejected)
      _ = try fixture.waitForAction(prefix: recoveryWaiting)
    }
    try requirePendingHealth()

    try manager.removeItem(at: holdPeers)
    let registrations = fixture.backupRegistration.deletingLastPathComponent()
    for peer in ["consume", "fallback"] {
      let file = registrations.appendingPathComponent("\(digest(peer)).json")
      let record = try Value.parseJSON(String(contentsOf: file, encoding: .utf8))
      let token = try #require(record["token"].string.flatMap(UUID.init(uuidString:)))
      _ = try fixture.waitForAction(prefix: "scheduled recovery peer \(token.uuidString)")
    }
    try withReconciliationHeld {
      try Data().write(to: verify)
      try fixture.writeGate(failsAfterRecovery ? "pending" : "healthy", to: probeGate)
      _ = try fixture.waitForAction(prefix: "scheduled recovery inventory waiting")
    }
    try requirePendingHealth()
    try fixture.writeGate("verified", to: probeGate)

    if failsAfterRecovery {
      let unhealthy = try fixture.waitForOneOff(backup) { $0["Health"] == "unhealthy" }
      try #require(unhealthy["State"] == "running" && unhealthy["Health"] == "unhealthy")
      let actions = try fixture.waitForAction(prefix: "start lifecycle-fallback-job-")
      #expect(!actions.contains { $0.hasPrefix("create lifecycle-consume-job-") })
      #expect(try fixture.record(backup)["status"]["startedDate"] == start)
      return
    }
    let healthy = try fixture.waitForOneOff(backup) { $0["Health"] == "healthy" }
    try #require(healthy["State"] == "running" && healthy["Health"] == "healthy")
    _ = try fixture.waitForAction(prefix: "start lifecycle-consume-job-")
    let actions = try fixture.waitForAction(prefix: "start lifecycle-fallback-job-")
    let failure = try #require(actions.firstIndex(of: rejected))
    let accepted = try #require(
      actions.firstIndex(of: "scheduled recovery probe \(recoveryProbe) accepted"))
    let verified = try #require(actions.firstIndex(of: "scheduled recovery inventory verified"))
    #expect(failure < accepted && accepted < verified)
    for peer in ["consume", "fallback"] {
      let create = try #require(
        actions.firstIndex { $0.hasPrefix("create lifecycle-\(peer)-job-") })
      #expect(verified < create)
    }
    #expect(actions.filter { $0 == rejected }.count == 1)
    #expect(
      actions.filter { $0 == "create \(backup)" || $0 == "start \(backup)" }
        == ["create \(backup)", "start \(backup)"])
    #expect(try fixture.record(backup)["status"]["startedDate"] == start)
  }

  @Test func scheduledAttachmentKeepsExitStatusAfterAppleLosesStartDate() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareLogGate()
    defer {
      closeFixturePipe(fixture.directory.appendingPathComponent("logging-gate"))
      try? fixture.succeeds(["down"])
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 100ms}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: fixture.directory.appendingPathComponent("wait-log-ready"))
    try Data("attached\n".utf8).write(to: fixture.directory.appendingPathComponent("attach-ready"))
    try fixture.recoverSchedules(missedFire)
    let running = try fixture.waitForOneOff(fixture.scheduledJobID) { $0["Health"] == "healthy" }
    try #require(running["Health"] == "healthy")
    let attachment = try fixture.launch(
      ["-p", "lifecycle", "attach", "--no-stdin", "backup"], capture: "attach-")
    defer {
      if attachment.child.isRunning {
        kill(attachment.child.processIdentifier, SIGKILL)
        attachment.child.waitUntilExit()
      }
    }
    try fixture.awaitLiveOutput("attached\n", file: "attach-output")
    try fixture.releaseLogGate("finish-reloaded:19")
    let result = try fixture.result(attachment)
    #expect(result.status == 19, Comment(rawValue: result.error))
    #expect(result.output.hasSuffix("after reload\n"))
    #expect(result.error == "final diagnostic\n")
    let waited = try fixture.invoke(["-p", "lifecycle", "wait", "backup"])
    #expect(waited.status == 19, Comment(rawValue: waited.output + waited.error))
    let row = try fixture.waitForOneOff(fixture.scheduledJobID) { $0["ExitCode"] == 19 }
    #expect(row["State"] == "exited" && row["ExitCode"] == 19)
  }

  @available(macOS 26, *)
  @Test(arguments: [Int32(0), 17])
  func waitReturnsScheduledExitDuringTerminalHostRefresh(_ code: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let refresh = fixture.directory.appendingPathComponent("scheduled-wait-refresh")
    let id = fixture.scheduledJobID
    defer {
      closeFixturePipe(refresh)
      try? fixture.releaseDetachedRun(id, code: Int(code))
      do {
        try fixture.succeeds(["down", "--remove-orphans"])
      } catch {
        Issue.record(error)
      }
    }

    try fixture.putNetworks(["shared"])
    try Data().write(to: fixture.directory.appendingPathComponent("hosts-observer-fixture"))
    let hostsLock = fixture.scheduledHostFile.deletingLastPathComponent().path + ".lock"
    try Data(hostsLock.utf8).write(
      to: fixture.directory.appendingPathComponent("scheduled-wait-hosts-lock"))
    try #require(mkfifo(refresh.path, 0o600) == 0)
    try fixture.startScheduledHostPublisher()
    _ = try fixture.waitForAction(prefix: "scheduled wait running refresh")
    let start = try #require(fixture.record(id)["status"]["startedDate"].string)
    try fixture.releaseDetachedRun(id, code: Int(code))
    _ = try fixture.waitForAction(prefix: "scheduled wait terminal refresh held")
    let terminal = try fixture.record(id)["status"]
    try #require(terminal["state"] == "stopped" && terminal["startedDate"].string == start)
    try #require(terminal["exitCode"].isNull)

    let waiter = try fixture.launch(
      ["-p", "lifecycle", "wait", "backup"], environment: ["COMPOSE_TEST_ATTACHED_WAIT": "1"])
    let result = try fixture.result(waiter, timeout: .seconds(8))
    #expect(result.status == code, Comment(rawValue: result.output + result.error))
    #expect(result.output.contains("container \"\(id)\" exited with status code \(code)"))
    try fixture.writeGate("release", to: refresh)
    let settled = try fixture.waitForOneOff(id) { row in
      code == 0 ? row.isNull : row["ExitCode"].int == Int(code)
    }
    if code == 0 {
      #expect(settled.isNull)
    } else {
      #expect(settled["State"] == "exited" && settled["ExitCode"].int == Int(code))
    }
  }

  @Test func scheduledJobWaitsForPresentOptionalServiceHealth() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck:
            test: [CMD, wait-log-probe]
            interval: 100ms
            start_interval: 100ms
            start_period: 30s
      jobs:
        backup:
          image: alpine:web
          network_mode: none
          depends_on:
            db: {condition: service_healthy, required: false}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: fixture.directory.appendingPathComponent("one-off-health-fixture"))
    try Data().write(to: fixture.directory.appendingPathComponent("trace-scheduled-inventory"))
    try fixture.recoverSchedules(missedFire, command: ["up", "-d"])

    let checked = try fixture.waitForAction(prefix: "scheduled inventory 4")
    #expect(!checked.contains("create \(fixture.scheduledJobID)"))
    let starting = try fixture.waitForOneOff("lifecycle-db-1") { $0["Health"] == "starting" }
    try #require(starting["Health"] == "starting")
    try Data().write(to: fixture.directory.appendingPathComponent("wait-log-ready"))
    _ = try fixture.waitForAction(prefix: "start \(fixture.scheduledJobID)")
  }

  @Test func scheduledJobUsesLiveHealthOfAnotherSchedule() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let holdObserver = fixture.directory.appendingPathComponent("scheduled-health-observer-held")
    defer {
      try? FileManager.default.removeItem(at: holdObserver)
      _ = try? fixture.invoke(["down"])
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck:
            test: [CMD, wait-log-probe]
            interval: 100ms
            start_interval: 100ms
            start_period: 30s
          triggers: {schedule: ["\(schedule)"]}
        consume:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try Data().write(to: fixture.directory.appendingPathComponent("one-off-health-fixture"))
    try Data().write(to: holdObserver)
    try Data().write(to: fixture.directory.appendingPathComponent("trace-scheduled-health"))
    try fixture.recoverSchedules(missedFire)

    _ = try fixture.waitForAction(prefix: "scheduled dependent sees backup before health")
    let unobserved = try fixture.waitForOneOff(fixture.scheduledJobID) {
      $0["State"] == "running" && $0["Health"] == ""
    }
    try #require(unobserved["State"] == "running" && unobserved["Health"] == "")
    try FileManager.default.removeItem(at: holdObserver)
    _ = try fixture.waitForAction(prefix: "scheduled backup probe pending")
    let starting = try fixture.waitForOneOff(fixture.scheduledJobID) { $0["Health"] == "starting" }
    try #require(starting["Health"] == "starting")

    try Data().write(to: fixture.directory.appendingPathComponent("wait-log-ready"))
    let actions = try fixture.waitForAction(prefix: "start lifecycle-consume-job-")
    let accepted = try #require(actions.firstIndex(of: "scheduled backup probe accepted"))
    let creation = try #require(
      actions.firstIndex { $0.hasPrefix("create lifecycle-consume-job-") })
    #expect(accepted < creation)
    let healthy = try fixture.waitForOneOff(fixture.scheduledJobID) { $0["Health"] == "healthy" }
    #expect(healthy["State"] == "running" && healthy["Health"] == "healthy")
  }

  @Test(arguments: ["service_healthy", "service_started"])
  func scheduledJobUsesLivePeerWhileAnOverlapIsQueued(_ condition: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["--profile", "consumer", "down"]) }
    let missed = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missed)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 100ms}
          triggers: {schedule: [{cron: "\(schedule)", concurrency: queue}]}
        consume:
          image: alpine:web
          network_mode: none
          profiles: [consumer]
          depends_on:
            backup: {condition: \(condition)}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.succeeds(["--profile", "consumer", "create"])
    let backup = fixture.backupRegistration
    let registrations = backup.deletingLastPathComponent()
    let consume = registrations.appendingPathComponent(digest("consume") + ".json")
    let saved = try Data(contentsOf: consume)
    let backupRegistration = try Data(contentsOf: backup)
    try fixture.succeeds(["--profile", "consumer", "down"])
    for name in ["wait-log-ready", "one-off-health-fixture"] {
      try Data().write(to: fixture.directory.appendingPathComponent(name))
    }

    let id = fixture.scheduledJobID
    var prior = try fixture.putLabeledContainer(
      id, service: "backup", state: "running",
      labels: [
        Label.oneOff: "true", Label.job: "backup", Label.hash: "prior",
        Label.runID: .string(UUID().uuidString),
      ])
    prior["configuration"]["image"]["descriptor"]["digest"] = "prior-image"
    prior["status"]["startedDate"] = "2026-01-01T01:00:00Z"
    try Data(prior.json().utf8).write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"))

    let manager = FileManager.default
    try manager.createDirectory(at: registrations, withIntermediateDirectories: true)
    let cursor: [FileAttributeKey: Any] = [.modificationDate: missed.addingTimeInterval(-60)]
    try backupRegistration.write(to: backup)
    try manager.setAttributes(cursor, ofItemAtPath: backup.path)
    try fixture.succeeds(["create"])
    let peer = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(peer["State"] == "running" && peer["Health"] == "healthy")
    let queue = backup.deletingPathExtension().appendingPathExtension("queue")
    try #require(manager.fileExists(atPath: queue.path))

    try saved.write(to: consume)
    try manager.setAttributes(cursor, ofItemAtPath: consume.path)
    try fixture.succeeds(["--profile", "consumer", "create"])
    _ = try fixture.waitForAction(prefix: "start lifecycle-consume-job-")
    #expect(manager.fileExists(atPath: queue.path))
    #expect(try fixture.record(id)["status"]["startedDate"] == prior["status"]["startedDate"])
  }

  @Test(arguments: [
    "disabled", "setup failure", "startup publication", "probe publication", "early exit",
  ])
  func scheduledJobSettlesUnavailableHealth(_ scenario: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let backup = fixture.scheduledJobID
    let holdObserver = fixture.directory.appendingPathComponent("scheduled-health-observer-held")
    var blockedPublication: URL?
    defer {
      try? manager.removeItem(at: holdObserver)
      if let blockedPublication { try? manager.removeItem(at: blockedPublication) }
      try? fixture.releaseDetachedRun(backup, code: 19)
      try? fixture.succeeds(["down"])
    }

    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    let healthcheck =
      scenario == "disabled"
      ? "{disable: true}"
      : "{test: [CMD, wait-log-probe], interval: 100ms, start_period: 30s, start_interval: 100ms}"
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: \(healthcheck)
          triggers: {schedule: ["\(schedule)"]}
        consume:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy}
          triggers: {schedule: ["\(schedule)"]}
        fallback:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_healthy, required: false}
            consume: {condition: service_completed_successfully, required: false}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.putImageHealthcheck(["CMD", "failing-probe"])
    try Data().write(to: holdObserver)
    for name in ["one-off-health-fixture", "trace-scheduled-health"] {
      try Data().write(to: fixture.directory.appendingPathComponent(name))
    }

    try fixture.recoverSchedules(missedFire)
    _ = try fixture.waitForAction(prefix: "scheduled dependent sees backup before health")
    let running = try fixture.waitForOneOff(backup) { $0["State"] == "running" }
    try #require(running["State"] == "running" && running["Health"] == "")
    switch scenario {
    case "disabled", "setup failure":
      try Data().write(
        to: fixture.directory.appendingPathComponent("reject-scheduled-health-metadata"))
    case "startup publication":
      let healthFile = try fixture.scheduledHealthFile()
      try manager.createDirectory(at: healthFile, withIntermediateDirectories: false)
      blockedPublication = healthFile
    case "probe publication":
      break
    case "early exit":
      try fixture.releaseDetachedRun(backup, code: 19)
      let exited = try fixture.waitForOneOff(backup) { $0["State"] == "exited" }
      try #require(exited["State"] == "exited")
    default:
      Issue.record("unknown scheduled health scenario \(scenario)")
      return
    }
    try manager.removeItem(at: holdObserver)
    let actions: [String]
    if scenario == "probe publication" {
      let starting = try fixture.waitForOneOff(backup) { $0["Health"] == "starting" }
      try #require(starting["State"] == "running" && starting["Health"] == "starting")
      actions = try fixture.withImmutableScheduledHealth {
        try fixture.releaseWaitReadiness()
        let actions = try fixture.waitForAction(prefix: "start lifecycle-fallback-job-")
        let row = try fixture.waitForOneOff(backup) { $0["State"] == "running" }
        #expect(row["State"] == "running" && row["Health"] == "")
        return actions
      }
    } else {
      actions = try fixture.waitForAction(prefix: "start lifecycle-fallback-job-")
    }

    #expect(!actions.contains { $0.hasPrefix("create lifecycle-consume-job-") })
    #expect(!actions.contains { $0.hasPrefix("probe ") })
    if scenario == "probe publication" {
      let accepted = try #require(actions.firstIndex(of: "scheduled backup probe accepted"))
      let fallback = try #require(
        actions.firstIndex { $0.hasPrefix("create lifecycle-fallback-job-") })
      #expect(accepted < fallback)
    } else {
      #expect(!actions.contains { $0.hasPrefix("scheduled backup probe") })
    }
    #expect(actions.contains("reject scheduled health metadata") == (scenario == "setup failure"))
    let settled = try fixture.waitForOneOff(backup) {
      scenario == "early exit" ? $0["ExitCode"] == 19 : $0["State"] == "running"
    }
    #expect(settled["Health"] == "")
    if scenario == "early exit" {
      #expect(settled["State"] == "exited" && settled["ExitCode"] == 19)
    } else {
      #expect(settled["State"] == "running")
    }
  }

  @Test func scheduledJobMasksStaleHealthyStateAfterProbePublicationFails() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    defer {
      try? fixture.releaseDetachedRun(id, code: 19)
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 100ms, retries: 1}
          triggers: {schedule: ["\(schedule)"]}
      """)
    for name in ["one-off-health-fixture", "trace-scheduled-health"] {
      try Data().write(to: fixture.directory.appendingPathComponent(name))
    }
    try fixture.releaseWaitReadiness()
    try fixture.recoverSchedules(missedFire)
    let healthy = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(healthy["State"] == "running" && healthy["Health"] == "healthy")

    try fixture.withImmutableScheduledHealth {
      try FileManager.default.removeItem(
        at: fixture.directory.appendingPathComponent("wait-log-ready"))
      _ = try fixture.waitForAction(prefix: "scheduled backup probe pending")
      let row = try fixture.waitForOneOff(id) { $0["Health"] == "" }
      #expect(row["State"] == "running" && row["Health"] == "")
    }
  }

  @Test(arguments: ["", ", start_period: 30s, start_interval: 100ms"])
  func resumedScheduleRestoresHealthObservationWithoutAnotherFire(_ startup: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let gate = fixture.directory.appendingPathComponent("scheduled-health-metadata-gate")
    defer {
      closeFixturePipe(gate)
      try? manager.removeItem(at: gate)
      do {
        try fixture.succeeds(["down"])
      } catch {
        Issue.record(error)
      }
    }
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 1h\(startup)}
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    try fixture.putImageHealthcheck(["CMD", "wait-log-probe"])
    try fixture.leaveInactiveBackupSchedule()
    let id = fixture.scheduledJobID
    let labels: Object = [
      Label.job: "backup", Label.hash: "fixture", Label.oneOff: "True",
      Label.runID: .string(UUID().uuidString),
    ]
    var run = try fixture.putLabeledContainer(
      id, service: "backup", state: "running", labels: labels)
    let imageDigest = try String(
      contentsOf: fixture.directory.appendingPathComponent("digest-db"), encoding: .utf8)
    run["configuration"]["image"]["descriptor"] = ["digest": .string(imageDigest)]
    run["configuration"]["platform"] = ["os": "linux", "architecture": "arm64"]
    run["status"]["startedDate"] = "2026-01-01T01:00:00Z"
    try Data(run.json().utf8).write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"), options: .atomic)
    try fixture.releaseWaitReadiness()
    try fixture.succeeds(["create"])
    let prior = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(prior["State"] == "running" && prior["Health"] == "healthy")
    let outgoing = try fixture.scheduledHealthFile()
    let health = try Data(contentsOf: outgoing)
    let registration = try Data(contentsOf: fixture.backupRegistration)
    try manager.removeItem(at: fixture.backupRegistration)
    let unobserved = try fixture.waitForOneOff(id) { $0["Health"] == "" }
    try #require(unobserved["State"] == "running" && unobserved["Health"] == "")
    try registration.write(to: fixture.backupRegistration, options: .atomic)
    try health.write(to: outgoing, options: .atomic)
    _ = try fixture.takeActions()

    try #require(mkfifo(gate.path, 0o600) == 0)
    try fixture.succeeds(["create"])
    _ = try fixture.waitForAction(prefix: "scheduled health metadata blocked")
    try health.write(to: outgoing, options: .atomic)
    let adopting = try fixture.waitForOneOff(id) { $0["State"] == "running" }
    let writer = open(gate.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    try #require(writer >= 0, "scheduled health metadata gate closed before ps completed")
    close(writer)
    #expect(adopting["State"] == "running")
    #expect(adopting["Health"] == "" || adopting["Health"] == "starting")
    try fixture.writeGate("continue", to: gate)

    let healthy = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    #expect(healthy["State"] == "running" && healthy["Health"] == "healthy")
    let actions = try fixture.takeActions()
    #expect(!actions.contains("create \(id)") && !actions.contains("start \(id)"))
  }

  @Test(arguments: [0, 19])
  func resumedScheduleSettlesAnAdoptedExitWithoutAnotherFire(code: Int) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 1h}
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    try fixture.leaveInactiveBackupSchedule()
    let id = fixture.scheduledJobID
    let labels: Object = [
      Label.job: "backup", Label.hash: "fixture", Label.oneOff: "True",
      Label.runID: .string(UUID().uuidString),
    ]
    var run = try fixture.putLabeledContainer(
      id, service: "backup", state: "running", labels: labels)
    run["configuration"]["image"]["descriptor"] = ["digest": "fixture-image"]
    run["status"]["startedDate"] = "2026-01-01T01:00:00Z"
    let record = fixture.directory.appendingPathComponent("records/\(id).json")
    try Data(run.json().utf8).write(to: record, options: .atomic)
    try fixture.releaseWaitReadiness()
    try fixture.succeeds(["create"])
    let running = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(running["State"] == "running" && running["Health"] == "healthy")

    run["status"]["state"] = "stopped"
    run["status"]["exitCode"] = .int(code)
    try Data(run.json().utf8).write(to: record, options: .atomic)
    if code == 0 {
      _ = try fixture.waitForAction(prefix: "delete \(id)")
      let removed = try fixture.waitForOneOff(id) { $0.isNull }
      #expect(removed.isNull)
      #expect(try fixture.containerIDs().isEmpty)
    } else {
      let result = fixture.backupRegistration.deletingPathExtension()
        .appendingPathExtension("result")
      let stopped = try fixture.waitForOneOff(id) { row in
        guard let contents = try? String(contentsOf: result, encoding: .utf8),
          let outcome = try? Value.parseJSON(contents)
        else { return false }
        return row["ExitCode"] == .int(code) && outcome["outcome"]["code"] == .int(code)
      }
      let outcome = try Value.parseJSON(String(contentsOf: result, encoding: .utf8))
      #expect(outcome["outcome"]["code"] == .int(code))
      #expect(stopped["State"] == "exited")
      #expect(try fixture.containerIDs() == [id])
    }
    let actions = try fixture.takeActions()
    #expect(!actions.contains("create \(id)") && !actions.contains("start \(id)"))
  }

  enum RecoveredCompletion: CaseIterable, Sendable {
    case success, differentRun, differentStart, differentCreation, nonzero, unknown, missing
  }

  @Test(arguments: RecoveredCompletion.allCases)
  func resumedScheduleUsesPrerequisiteAlreadyExitedSuccessfully(_ completion: RecoveredCompletion)
    throws
  {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let backup = fixture.scheduledJobID
    let consume = "lifecycle-consume-job-" + digest("lifecycle.consume").prefix(12)
    let fallback = "lifecycle-fallback-job-" + digest("lifecycle.fallback").prefix(12)
    defer {
      for id in [backup, consume, fallback] { try? fixture.releaseDetachedRun(id, code: 0) }
      try? fixture.succeeds(["down"])
    }

    let missed = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missed)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, wait-log-probe], interval: 100ms}
          triggers: {schedule: ["\(schedule)"]}
        consume:
          image: alpine:db
          network_mode: none
          depends_on:
            backup: {condition: service_completed_successfully}
          triggers: {schedule: ["\(schedule)"]}
        fallback:
          image: alpine:db
          network_mode: none
          depends_on:
            consume: {condition: service_completed_successfully, required: false}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.succeeds(["create"])
    let jobs = fixture.backupRegistration.deletingLastPathComponent()
    let registrations = ["consume", "fallback"].map {
      jobs.appendingPathComponent(digest($0) + ".json")
    }
    let backupData = try Data(contentsOf: fixture.backupRegistration)
    let dependentData = try registrations.map { try Data(contentsOf: $0) }
    try fixture.succeeds(["down"])

    let manager = FileManager.default
    let cursor = missed.addingTimeInterval(-60)
    try manager.createDirectory(at: jobs, withIntermediateDirectories: true)
    try backupData.write(to: fixture.backupRegistration)
    try manager.setAttributes(
      [.modificationDate: cursor], ofItemAtPath: fixture.backupRegistration.path)
    for marker in ["observe-existing-job", "hosts-observer-fixture", "trace-scheduled-health"] {
      try Data().write(to: fixture.directory.appendingPathComponent(marker))
    }
    for (file, data) in zip(registrations, dependentData) { try data.write(to: file) }
    let leases = try registrations.map { try fixture.holdScheduleRegistration($0) }
    defer { for lease in leases { try? lease.close() } }
    try fixture.releaseWaitReadiness()
    try fixture.succeeds(["create"])
    _ = try fixture.waitForAction(prefix: "scheduled backup probe accepted")

    let code = completion == .nonzero ? 19 : 0
    var record = try fixture.record(backup)
    var status = record["status"].object
    status["state"] = "stopped"
    status["exitCode"] = completion == .unknown ? nil : .int(code)
    if completion == .differentStart { status["startedDate"] = "2026-01-01T02:00:00Z" }
    record["status"] = .object(status)
    if completion == .differentRun {
      record["configuration"]["labels"][Label.runID] = .string(UUID().uuidString)
    } else if completion == .differentCreation {
      record["configuration"]["creationDate"] = "2026-01-02T00:00:00Z"
    }

    try fixture.restartBackupSchedule {
      try fixture.releaseDetachedRun(backup, code: code)
      let stopped = try fixture.waitForOneOff(backup) { $0["State"] == "exited" }
      try #require(stopped["State"] == "exited")
      let path = fixture.directory.appendingPathComponent("records/\(backup).json")
      if completion == .missing {
        try manager.removeItem(at: path)
      } else {
        try Data(record.json().utf8).write(to: path, options: .atomic)
      }
      for file in registrations {
        try manager.setAttributes([.modificationDate: cursor], ofItemAtPath: file.path)
      }
      for lease in leases { try lease.close() }
      _ = try fixture.takeActions()
    }

    if completion == .success {
      let dependent = try fixture.waitForOneOff(consume) { $0["State"] == "running" }
      try #require(dependent["State"] == "running")
      try fixture.releaseDetachedRun(consume, code: 0)
    }
    let actions = try fixture.waitForAction(prefix: "start \(fallback)")
    if completion != .success {
      #expect(actions.allSatisfy { !$0.contains(consume) && !$0.contains(backup) })
      if completion == .missing {
        #expect(try !fixture.containerIDs().contains(backup))
      } else {
        #expect(try fixture.record(backup) == record)
      }
    }
  }

  @Test func invalidScheduledJobHealthFailsBeforeConvergence() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          healthcheck: {test: [CMD, one-off-probe], start_interval: 1s}
          triggers: {schedule: ["0 0 31 2 *"]}
      """)
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains("healthcheck.start_interval requires healthcheck.start_period"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(
    arguments: [
      ("driver: syslog", "needs an external logging driver: syslog"),
      ("driver: local, options: {mode: invalid}", "must be blocking or non-blocking"),
    ], [["create"], ["up", "-d"], ["run", "--rm", "-T", "backup"]])
  func invalidJobLoggingFailsBeforeConvergence(
    _ field: (logging: String, diagnostic: String), _ command: [String]
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["-p", "lifecycle", "down"]) }
    let trigger = command.first == "run" ? "manual: true" : #"schedule: ["0 0 31 2 *"]"#
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
      jobs:
        backup:
          image: alpine:web
          network_mode: none
          depends_on: [db]
          logging: {\(field.logging)}
          triggers: {\(trigger)}
      """)
    let result = try fixture.invoke(command)
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains(field.diagnostic), Comment(rawValue: result.error))
    #expect(try fixture.takeActions().isEmpty)
    let down = try fixture.invoke(["-p", "lifecycle", "--dry-run", "down"])
    #expect(down.status == 0, Comment(rawValue: down.error))
    #expect(!down.error.contains("remove schedule for job backup"))
  }

  @Test(arguments: ["none", "local"])
  func retainedScheduledJobHonorsLoggingDriver(_ driver: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer {
      closeFixturePipe(fixture.directory.appendingPathComponent("logging-gate"))
      _ = try? fixture.invoke(["-p", "lifecycle", "down"])
    }
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missedFire)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          logging: {driver: \(driver)}
          triggers: {schedule: ["\(schedule)"]}
      """)
    let marker = "scheduled job output\n"
    try fixture.prepareLogGate(seed: marker)
    try fixture.recoverSchedules(missedFire)
    try fixture.releaseLogGate("finish:19")
    let row = try fixture.waitForOneOff(fixture.scheduledJobID) { $0["ExitCode"] == 19 }
    try #require(row["State"] == "exited" && row["ExitCode"] == 19)

    let file = try fixture.invoke(["-f", "compose.yaml", "logs", "backup"])
    #expect(file.status != 0 && file.error.contains("can only be triggered"))
    let history = try fixture.invoke(["-p", "lifecycle", "logs", "--no-log-prefix", "backup"])
    try #require(history.status == 0, Comment(rawValue: history.error))
    if driver == "none" {
      #expect(history.output.isEmpty)
      #expect(history.error.contains("configured logging driver does not support reading"))
    } else {
      #expect(history.output == marker + "after\n")
    }
  }

  @Test(arguments: [0, 19])
  func scheduledJobsWaitForRuntimeCleanup(code: Int) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.recoverMissedScheduledJob(code: code, restart: false)
    let result = try fixture.waitForScheduledJob { row in
      code == 0 ? row.isNull : row["ExitCode"].int == code
    }
    if code == 0 {
      #expect(result.isNull)
    } else {
      #expect(result["State"] == "exited")
      #expect(result["ExitCode"].int == code)
    }
  }

  @Test(arguments: [0, 19])
  func scheduledJobCompletionCannotAffectALaterStart(code: Int) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.recoverMissedScheduledJob(code: code, restart: true)
    _ = try fixture.waitForScheduledJob { $0["State"] == "exited" }
    let result = try fixture.waitForScheduledJob { row in
      row.isNull || !row["ExitCode"].isNull
    }
    #expect(result["State"] == "exited")
    #expect(result["ExitCode"].isNull)
  }

  @Test(arguments: [false, true])
  func overlappingSchedulesQueueOneFireBehindAnExistingRun(interrupt: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try fixture.recoverMissedScheduledJob(
      code: 19, restart: false, existingRun: true, interruptSchedule: interrupt)
    #expect(try fixture.takeActions().isEmpty)
    try fixture.finishExistingJob()
    let result = try fixture.waitForScheduledJob { $0["ExitCode"] == 19 }
    #expect(result["State"] == "exited")
    #expect(result["ExitCode"] == 19)
    let id = fixture.scheduledJobID
    #expect(try fixture.takeActions() == ["delete \(id)", "create \(id)", "start \(id)"])
  }

  @Test func waitKeepsAnExitAcrossQueuedReplacementAndCleanup() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let gate = fixture.directory.appendingPathComponent("scheduled-wait-inventory-gate")
    defer {
      closeFixturePipe(gate)
      try? fixture.succeeds(["down"])
    }
    try #require(mkfifo(gate.path, 0o600) == 0)
    try fixture.recoverMissedScheduledJob(code: 0, restart: false, existingRun: true)
    let id = fixture.scheduledJobID
    let waiter = try fixture.launch(
      ["-p", "lifecycle", "wait", "backup"], environment: ["COMPOSE_TEST_ATTACHED_WAIT": "1"])
    _ = try fixture.waitForAction(prefix: "scheduled waiter inventory held")
    try #require(waiter.child.isRunning)
    try fixture.finishExistingJob(exitCode: 17)
    _ = try fixture.waitForAction(prefix: "start \(id)")
    _ = try fixture.waitForAction(prefix: "delete \(id)")
    #expect(try fixture.waitForScheduledJob { $0.isNull }.isNull)
    try fixture.writeGate("release", to: gate)
    let result = try fixture.result(waiter, timeout: .seconds(8))
    #expect(result.status == 17, Comment(rawValue: result.error))
    #expect(result.output == "container \"\(id)\" exited with status code 17\n")
  }

  @Test(arguments: [0, 1, 2, 3])
  func queuedScheduleRetriesAfterInventoryFailsBeforeLaunch(successfulSnapshots: Int) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    do {
      defer {
        do {
          try fixture.succeeds(["down"])
        } catch {
          Issue.record(error)
        }
      }
      try fixture.recoverMissedScheduledJob(code: 19, restart: false, existingRun: true)
      #expect(try fixture.takeActions().isEmpty)
      try "\(id) \(successfulSnapshots)\n".write(
        to: fixture.directory.appendingPathComponent("reject-scheduled-inventory"),
        atomically: true, encoding: .utf8)

      try fixture.finishExistingJob()
      _ = try fixture.waitForAction(prefix: "reject scheduled inventory \(id)")
      let result = try fixture.waitForScheduledJob { $0["ExitCode"] == 19 }
      #expect(result["State"] == "exited")
      #expect(result["ExitCode"] == 19)
    }
    let launch = try fixture.takeActions().filter {
      ["reject scheduled inventory \(id)", "create \(id)", "start \(id)"].contains($0)
    }
    #expect(launch == ["reject scheduled inventory \(id)", "create \(id)", "start \(id)"])
  }

  @Test func rejectedScheduledStartRemovesItsUnstartedContainer() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    try Data().write(to: fixture.directory.appendingPathComponent("reject-start"))
    try fixture.recoverMissedScheduledJob(code: 0, restart: false)
    let result = try fixture.waitForScheduledJob { $0.isNull }
    #expect(result.isNull)
    let id = fixture.scheduledJobID
    #expect(try fixture.takeActions() == ["create \(id)", "start \(id)", "delete \(id)"])
  }

  @Test(arguments: ["volume-inventory", "volume-list", "hosts-inventory", "volume-delete"])
  func queuedScheduleRecoversAfterDeletingItsPriorRun(failure: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    let fault = fixture.directory.appendingPathComponent("scheduled-runtime-fault")
    defer {
      try? FileManager.default.removeItem(at: fault)
      try? fixture.succeeds(["down"])
    }
    try fixture.prepareQueuedJobReplacement(failure: failure)
    try fixture.finishExistingJob()

    let rejection = "reject scheduled \(failure)"
    let failed = try fixture.waitForAction(prefix: rejection)
    let deleted = try #require(failed.firstIndex(of: "delete \(id)"))
    let rejected = try #require(failed.firstIndex(of: rejection))
    #expect(deleted < rejected)
    if failure == "volume-delete" {
      let stalled = try fixture.waitForAction(prefix: "scheduled cleanup still blocked")
      #expect(!stalled.contains("create \(id)"))
      #expect(try fixture.scheduledVolumeIDs() == ["prior-job-data", "shared-job-data"])
      try FileManager.default.removeItem(at: fault)
    }

    let result = try fixture.waitForScheduledJob { $0["ExitCode"] == 19 }
    try #require(result["State"] == "exited" && result["ExitCode"] == 19)
    #expect(try fixture.addresses("backup-target", in: id) == ["192.0.2.19"])
    #expect(try fixture.scheduledVolumeIDs() == ["shared-job-data"])
    let actions = try fixture.takeActions()
    let launch = ["delete \(id)", "create \(id)", "start \(id)"]
    #expect(actions.filter { launch.contains($0) } == launch)
    let create = try #require(actions.firstIndex(of: "create \(id)"))
    #expect(rejected < create)
    let cleanup = try #require(actions.firstIndex(of: "volume delete prior-job-data"))
    #expect(cleanup < create)
    try fixture.succeeds(["down"])
    #expect(try fixture.containerIDs() == ["unrelated-volume-user"])
    #expect(try fixture.scheduledVolumeIDs() == ["shared-job-data"])
    #expect(!FileManager.default.fileExists(atPath: fixture.scheduledHostsSettings.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.scheduledHostFile.path))
  }

  @Test func rejectedQueuedLaunchKeepsThePriorJob() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let source = "external-volume-source"
    _ = try fixture.putLabeledContainer(
      source, service: "outside", state: "stopped", labels: [Label.project: "other"])
    try fixture.recoverMissedScheduledJob(
      code: 19, restart: false, existingRun: true, volumeSource: source)
    try FileManager.default.removeItem(
      at: fixture.directory.appendingPathComponent("records/\(source).json"))
    try fixture.finishExistingJob()

    let result = fixture.backupRegistration.deletingPathExtension().appendingPathExtension("result")
    let resultPath = String(result.path.dropFirst(fixture.directory.path.count + 1))
    try #require(
      fixture.waitForOutput(#""started":false"#, file: resultPath, timeout: .seconds(10)))
    let jobs = try fixture.invoke(["ps", "-a", "--format", "json"])
    try #require(jobs.status == 0)
    #expect(jobs.output.contains(fixture.scheduledJobID))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func replacementDuringQueuedRetirementKeepsThePriorVolume() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let id = fixture.scheduledJobID
    try fixture.prepareQueuedJobReplacement(failure: "prior-replaced")
    var replacement = try fixture.record(id)
    replacement["configuration"]["creationDate"] = "2026-01-02T00:00:00Z"
    replacement["configuration"]["labels"][Label.project] = "other"
    replacement["configuration"]["mounts"] = []
    replacement["status"] = ["state": "stopped"]
    try replacement.json().write(
      to: fixture.directory.appendingPathComponent("replacement-scheduled-run"), atomically: true,
      encoding: .utf8)
    try fixture.finishExistingJob()

    _ = try fixture.waitForAction(prefix: "replace prior scheduled run")
    try fixture.succeeds(["down"])
    #expect(try fixture.containerIDs() == [id, "unrelated-volume-user"])
    #expect(try fixture.scheduledVolumeIDs() == ["prior-job-data", "shared-job-data"])
    let actions = try fixture.takeActions()
    #expect(!actions.contains("delete \(id)"))
    #expect(!actions.contains("volume delete prior-job-data"))
  }

  @Test func acceptedQueuedScheduleDoesNotRepeatARejectedCreateAfterRestart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let id = fixture.scheduledJobID
    try fixture.prepareQueuedJobReplacement(failure: "create")
    let queue = fixture.backupRegistration.deletingPathExtension().appendingPathExtension("queue")
    try #require(FileManager.default.fileExists(atPath: queue.path))
    try fixture.finishExistingJob()
    _ = try fixture.waitForAction(prefix: "reject scheduled create")
    try fixture.succeeds(["create"])
    #expect(!FileManager.default.fileExists(atPath: queue.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.scheduledHostsSettings.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.scheduledHostFile.path))
    #expect(try fixture.scheduledVolumeIDs() == ["shared-job-data"])

    try fixture.restartBackupSchedule()
    try fixture.succeeds(["down"])
    #expect(try fixture.containerIDs() == ["unrelated-volume-user"])
    let actions = try fixture.takeActions()
    #expect(
      actions.filter { ["delete \(id)", "create \(id)", "start \(id)"].contains($0) }
        == ["delete \(id)", "create \(id)"])
  }

  @Test func restartedQueuedScheduleRetainsCompletedPrerequisite() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = fixture.scheduledJobID
    let fault = fixture.directory.appendingPathComponent("scheduled-runtime-fault")
    defer {
      try? FileManager.default.removeItem(at: fault)
      try? fixture.succeeds(["down"])
    }
    try fixture.prepareQueuedJobReplacement(failure: "volume-delete", prerequisite: true)
    try fixture.finishExistingJob()
    let stalled = try fixture.waitForAction(prefix: "reject scheduled volume-delete")
    #expect(stalled.contains { $0.hasPrefix("delete lifecycle-zprepare-job-") })
    #expect(!stalled.contains("create \(id)"))

    try fixture.succeeds(["create"])
    try fixture.restartBackupSchedule()
    try FileManager.default.removeItem(at: fault)
    let result = try fixture.waitForScheduledJob { $0["ExitCode"] == 19 }
    try #require(result["State"] == "exited" && result["ExitCode"] == 19)
    #expect(try fixture.scheduledVolumeIDs() == ["shared-job-data"])
    let actions = try fixture.takeActions()
    #expect(actions.filter { $0.hasPrefix("start lifecycle-zprepare-job-") }.count == 1)
    #expect(actions.filter { $0 == "start \(id)" }.count == 1)
    #expect(try fixture.containerIDs() == [id, "unrelated-volume-user"])
  }

  @Test func scheduledJobReceivesTheModelEndpointResolvedAtRegistration() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let endpoint = "https://models.example.test/v1"
    try fixture.recoverMissedScheduledJob(code: 19, restart: false, modelEndpoint: endpoint)
    let result = try fixture.waitForScheduledJob { $0["ExitCode"] == 19 }
    #expect(result["ExitCode"] == 19)
    let modelEnvironment = try String(
      contentsOf: fixture.directory.appendingPathComponent("job-model-environment"),
      encoding: .utf8)
    #expect(modelEnvironment == "MODEL_URL=\(endpoint)\n")
  }

  @Test(arguments: [false, true])
  func recoveredQueuedJobUsesPriorPeerSuccessAfterASkip(peerAccountedForOverlap: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let missed = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missed)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          triggers: {schedule: [{cron: "\(schedule)", missed_fires: skip, concurrency: forbid}]}
        consume:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_completed_successfully}
          triggers: {schedule: [{cron: "\(schedule)", concurrency: queue}]}
      """)
    try fixture.succeeds(["create"])
    let backup = fixture.backupRegistration
    let jobs = backup.deletingLastPathComponent()
    let consume = jobs.appendingPathComponent(digest("consume") + ".json")
    let backupRegistration = try Data(contentsOf: backup)
    let consumeRegistration = try Data(contentsOf: consume)
    let backupIdentity = try JSONDecoder().decode(JobRegistration.self, from: backupRegistration)
      .identity
    let consumeIdentity = try JSONDecoder().decode(JobRegistration.self, from: consumeRegistration)
      .identity
    try fixture.succeeds(["down"])

    let manager = FileManager.default
    try manager.createDirectory(at: jobs, withIntermediateDirectories: true)
    try backupRegistration.write(to: backup)
    try consumeRegistration.write(to: consume)
    let peerCursor = peerAccountedForOverlap ? missed : missed.addingTimeInterval(-60)
    try manager.setAttributes([.modificationDate: peerCursor], ofItemAtPath: backup.path)
    let prior = ScheduledJobResult(
      registration: backupIdentity, outcome: JobOutcome(started: true, code: 0))
    try JSONEncoder().encode(prior).write(
      to: backup.deletingPathExtension().appendingPathExtension("result"))
    let pending: Value = [
      "registration": .string(consumeIdentity.uuidString),
      "minute": .int(Int(missed.timeIntervalSince1970 / 60)),
    ]
    try Data(pending.json().utf8).write(
      to: consume.deletingPathExtension().appendingPathExtension("queue"))

    let peerLease = try fixture.holdScheduleRegistration(backup)
    defer { try? peerLease.close() }
    try "19 0\n".write(
      to: fixture.directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)
    try Data().write(to: fixture.directory.appendingPathComponent("trace-scheduled-inventory"))
    try fixture.succeeds(["create"])
    _ = try fixture.waitForAction(prefix: "scheduled inventory 1")
    try peerLease.close()

    let consumeStart = "start lifecycle-consume-job-"
    let actions = try fixture.waitForAction(prefix: consumeStart)
    #expect(!actions.contains("start \(fixture.scheduledJobID)"))
  }

  @Test(arguments: [false, true])
  func scheduledJobRequiresTheEligiblePeerRun(queued: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let missed = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missed)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          triggers: {schedule: [{cron: "\(schedule)", concurrency: queue}]}
        consume:
          image: alpine:web
          network_mode: none
          depends_on:
            backup: {condition: service_completed_successfully}
          triggers: {schedule: ["\(schedule)"]}
      """)
    try fixture.succeeds(["create"])
    let backup = fixture.backupRegistration
    let jobs = backup.deletingLastPathComponent()
    let consume = jobs.appendingPathComponent(digest("consume") + ".json")
    let backupRegistration = try Data(contentsOf: backup)
    let consumeRegistration = try Data(contentsOf: consume)
    let registration = try JSONDecoder().decode(JobRegistration.self, from: backupRegistration)
    try fixture.succeeds(["down"])

    let manager = FileManager.default
    try manager.createDirectory(at: jobs, withIntermediateDirectories: true)
    try backupRegistration.write(to: backup)
    try consumeRegistration.write(to: consume)
    let cursor = missed.addingTimeInterval(-60)
    try manager.setAttributes([.modificationDate: cursor], ofItemAtPath: consume.path)
    if !queued {
      try manager.setAttributes([.modificationDate: cursor], ofItemAtPath: backup.path)
    }
    let prior = ScheduledJobResult(
      registration: registration.identity, outcome: JobOutcome(started: true, code: 0))
    try JSONEncoder().encode(prior).write(
      to: backup.deletingPathExtension().appendingPathExtension("result"))
    let queue = backup.deletingPathExtension().appendingPathExtension("queue")
    if queued {
      let pending: Value = [
        "registration": .string(registration.identity.uuidString),
        "minute": .int(Int(missed.timeIntervalSince1970 / 60)),
      ]
      try Data(pending.json().utf8).write(to: queue)
    }

    let peerLease = try fixture.holdScheduleRegistration(backup)
    defer { try? peerLease.close() }
    try "19 0\n".write(
      to: fixture.directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)
    try Data().write(to: fixture.directory.appendingPathComponent("trace-scheduled-inventory"))
    try fixture.succeeds(["create"])
    let id = "lifecycle-consume-job-" + digest("lifecycle.consume").prefix(12)
    let blocked = try scheduledActionsAfterAdmissionCheck(fixture)
    try #require(!blocked.contains("create \(id)"))

    if queued {
      try manager.removeItem(at: queue)
      _ = try fixture.waitForAction(prefix: "start \(id)")
    } else {
      try peerLease.close()
      let result =
        "Library/Application Support/container-compose/jobs/\(digest("lifecycle"))/\(digest("consume")).result"
      try #require(fixture.waitForOutput("\"started\"", file: result, timeout: .seconds(8)))
      #expect(try fixture.takeActions().allSatisfy { !$0.contains(id) })
    }
  }

  @Test(arguments: [nil, 0, 19] as [Int?])
  func scheduledJobWaitsForAnOrdinaryServiceToFinishRestarting(_ code: Int?) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let missed = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missed)
    let services = """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: any, max_attempts: 1, delay: \(code == nil ? "1m" : "6s")}
      """
    let project =
      services + "\n" + """
        jobs:
          backup:
            image: alpine:web
            network_mode: none
            depends_on:
              db: {condition: service_completed_successfully}
            triggers: {schedule: ["\(schedule)"]}
        """
    try fixture.writeProject(project)
    try fixture.succeeds(["create"])
    let registration = fixture.backupRegistration
    let saved = try Data(contentsOf: registration)
    try fixture.succeeds(["down"])

    try fixture.writeProject(services)
    try fixture.prepareLogGate()
    defer { closeFixturePipe(fixture.directory.appendingPathComponent("logging-gate")) }
    try fixture.succeeds(["up", "-d", "db"])
    try fixture.releaseLogGate("finish:0")
    let db = "lifecycle-db-1"
    let restarting = try fixture.waitForOneOff(db) { $0["State"] == "restarting" }
    try #require(restarting["State"] == "restarting")
    let exitStatus =
      "Library/Application Support/container-compose/files/\(digest("lifecycle"))/\(digest(db))/exit-status.json"
    try #require(fixture.waitForOutput("\"code\":0", file: exitStatus, timeout: .seconds(5)))

    try fixture.writeProject(project)
    let manager = FileManager.default
    try manager.createDirectory(
      at: registration.deletingLastPathComponent(), withIntermediateDirectories: true)
    try saved.write(to: registration)
    try manager.setAttributes(
      [.modificationDate: missed.addingTimeInterval(-60)], ofItemAtPath: registration.path)
    try Data().write(to: fixture.directory.appendingPathComponent("trace-scheduled-inventory"))
    try fixture.succeeds(["create"])
    let id = fixture.scheduledJobID
    let blocked = try scheduledActionsAfterAdmissionCheck(fixture)
    try #require(!blocked.contains("create \(id)"))

    guard let code else {
      try fixture.succeeds(["stop", "db"])
      _ = try fixture.waitForAction(prefix: "start \(id)")
      return
    }
    if blocked.filter({ $0 == "start \(db)" }).count < 2 {
      _ = try fixture.waitForAction(prefix: "start \(db)")
    }
    let attempt = try fixture.waitForOneOff(db) { $0["State"] == "running" }
    try #require(attempt["State"] == "running")
    try fixture.releaseLogGate("finish:\(code)")
    let final = try fixture.waitForDatabaseExit()
    try #require(final["State"] == "exited" && final["ExitCode"].int == code)
    if code == 0 {
      _ = try fixture.waitForAction(prefix: "start \(id)")
    } else {
      let result =
        "Library/Application Support/container-compose/jobs/\(digest("lifecycle"))/\(digest("backup")).result"
      try #require(fixture.waitForOutput("\"started\":false", file: result, timeout: .seconds(8)))
      #expect(try fixture.takeActions().allSatisfy { !$0.contains(id) })
    }
  }

  @Test(
    arguments: [(true, 0), (true, 19), (false, 19), (true, nil), (false, nil)] as [(Bool, Int?)])
  func scheduledJobUsesTheFinalAttemptWhenAnInventorySnapshotCrossesARetry(
    required: Bool, code: Int?
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let missed = Date.now.addingTimeInterval(-180)
    let schedule = try fixture.missedSchedule(missed)
    let services = """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: on-failure, max_attempts: 1, delay: 0s}
        keeper: {image: 'alpine:web', network_mode: none}
      """
    let project =
      services + "\n" + """
        jobs:
          backup:
            image: alpine:web
            network_mode: none
            depends_on:
              db: {condition: service_completed_successfully, required: \(required)}
            triggers: {schedule: ["\(schedule)"]}
        """
    try fixture.writeProject(project)
    try fixture.succeeds(["create", "keeper"])
    let registration = fixture.backupRegistration
    let saved = try Data(contentsOf: registration)
    try fixture.succeeds(["down"])
    try fixture.writeProject(services)

    let startGate = fixture.directory.appendingPathComponent("retry-start-gate")
    let inventoryGate = fixture.directory.appendingPathComponent("retry-inventory-gate")
    defer {
      for gate in [
        startGate, inventoryGate, fixture.directory.appendingPathComponent("logging-gate"),
      ] {
        closeFixturePipe(gate)
      }
    }
    let db = "lifecycle-db-1"
    if code != nil {
      try fixture.prepareLogGate()
      try #require(mkfifo(startGate.path, 0o600) == 0)
      try #require(mkfifo(inventoryGate.path, 0o600) == 0)
      try fixture.succeeds(["up", "-d", "db"])
      try fixture.releaseLogGate("finish:43")
      _ = try fixture.waitForAction(prefix: "retry start held")
    }

    let jobResult = fixture.directory.appendingPathComponent("job-result")
    if code == nil {
      try "0 0\n".write(to: jobResult, atomically: true, encoding: .utf8)
    }
    try fixture.writeProject(project)
    let manager = FileManager.default
    try manager.createDirectory(
      at: registration.deletingLastPathComponent(), withIntermediateDirectories: true)
    try saved.write(to: registration)
    try manager.setAttributes(
      [.modificationDate: missed.addingTimeInterval(-60)], ofItemAtPath: registration.path)
    try Data().write(to: fixture.directory.appendingPathComponent("trace-scheduled-inventory"))
    try fixture.succeeds(["create", "keeper"])

    if let code {
      _ = try fixture.waitForAction(prefix: "retry inventory held")
      let old = try fixture.record(db)["status"]
      try #require(old["state"] == "stopped")
      try fixture.writeGate("release", to: startGate)
      let attempt = try fixture.waitForOneOff(db) { $0["State"] == "running" }
      try #require(attempt["State"] == "running")
      try fixture.releaseLogGate("finish:\(code)")
      let final = try fixture.waitForDatabaseExit()
      try #require(final["State"] == "exited" && final["ExitCode"].int == code)
      try #require(fixture.record(db)["status"]["startedDate"] != old["startedDate"])
      try "0 0\n".write(to: jobResult, atomically: true, encoding: .utf8)
      try fixture.writeGate("release", to: inventoryGate)
    } else {
      try #require(!fixture.containerIDs().contains(db))
    }

    let id = fixture.scheduledJobID
    if code == 0 || !required {
      let actions = try fixture.waitForAction(prefix: "delete \(id)")
      #expect(actions.filter { $0 == "start \(id)" }.count == 1)
    } else {
      let result = registration.deletingPathExtension().appendingPathExtension("result")
      let relative = String(result.path.dropFirst(fixture.directory.path.count + 1))
      try #require(fixture.waitForOutput("\"started\":false", file: relative, timeout: .seconds(8)))
      let actions = try fixture.takeActions()
      #expect(actions.allSatisfy { !$0.contains(id) })
      if code == nil {
        #expect(!actions.contains("scheduled inventory 3"))
        #expect(
          !fixture.waitForOutput("scheduled inventory 3\n", file: "actions", timeout: .seconds(2)))
      }
    }
  }

  private func scheduledActionsAfterAdmissionCheck(_ fixture: LifecycleFixture) throws -> [String] {
    _ = try fixture.waitForAction(prefix: "scheduled inventory 4")
    let lock = open(fixture.projectMutationLock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    try #require(lock >= 0)
    defer { close(lock) }
    try #require(flock(lock, LOCK_EX) == 0)
    return try fixture.takeActions()
  }

  @Test func invalidSchedulesFailBeforeConvergenceAndInactiveJobsAreSkipped() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
      jobs:
        nightly:
          profiles: [maintenance]
          image: alpine:web
          network_mode: none
          triggers:
            schedule: [{cron: "0 3 * * *", timezone: Invalid/Zone}]
      """)
    let result = try fixture.invoke(["--profile", "maintenance", "up", "-d"])
    #expect(result.status != 0 && result.error.contains("Invalid/Zone"))
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
  }

  @Test func scheduledJobsRespectProfilesServiceSelectionAndOrphanCleanup() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let service = """
      services:
        db: {image: 'alpine:db', network_mode: none}

      """
    let job = """
      jobs:
        backup:
          image: alpine:web
          network_mode: none
          profiles: [backup]
          triggers: {schedule: ["0 0 31 2 *"]}
      """
    try fixture.writeProject(service + job)
    try fixture.succeeds(["--profile", "backup", "up", "-d"])
    try fixture.succeeds(["up", "-d", "--remove-orphans"])
    try fixture.succeeds(["down", "db"])
    let preserved = try fixture.invoke(["--dry-run", "-p", "lifecycle", "down"])
    #expect(preserved.error.contains("remove schedule for job backup"))
    try fixture.writeProject(service)
    let orphan = try fixture.invoke(["up", "-d"])
    #expect(orphan.status == 0 && orphan.error.contains("orphan job backup"))
    try fixture.succeeds(["up", "-d", "--remove-orphans"])
    let cancelled = try fixture.invoke(["--dry-run", "-p", "lifecycle", "down"])
    #expect(cancelled.status == 0 && !cancelled.error.contains("remove schedule"))
  }

  @Test(arguments: ["exited", "running"], [false, true])
  func orphanedScheduleReclaimsOnlyUnusedOwnedAnonymousVolumes(
    _ state: String, interrupted: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down"]) }
    let service = """
      services:
        db: {image: 'alpine:db', network_mode: none}

      """
    try fixture.writeProject(
      service + """
        jobs:
          backup:
            image: alpine:db
            network_mode: none
            volumes: [/scratch]
            triggers: {schedule: ["0 0 31 2 *"]}
        """)
    try fixture.succeeds(["up", "-d"])
    let id = fixture.scheduledJobID
    var run = try fixture.putLabeledContainer(
      id, service: "backup", state: state,
      labels: [Label.job: "backup", Label.hash: "fixture", Label.oneOff: "True"])
    let mounts = ["job-data", "shared-data", "foreign-data", "native-data", "named-data"]
    run["configuration"]["mounts"] = .array(
      mounts.map { ["type": ["volume": ["name": .string($0)]]] })
    run["status"]["startedDate"] = "2026-01-01T01:00:00Z"
    if state == "exited" { run["status"]["exitCode"] = 7 }
    try run.json().write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"), atomically: true,
      encoding: .utf8)
    _ = try fixture.putLabeledContainer(
      "foreign-container", service: "web", state: "stopped", labels: [Label.project: "foreign"],
      volume: "shared-data")
    let volumeOwners: [(String, String?)] = [
      ("job-data", "lifecycle"), ("shared-data", "lifecycle"), ("unrelated-data", "lifecycle"),
      ("foreign-data", "foreign"), ("native-data", nil), ("named-data", "lifecycle"),
    ]
    let volumes: [Value] = volumeOwners.map { name, owner in
      var labels: Object = ["com.apple.container.resource.anonymous": ""]
      if let owner { labels[Label.project] = .string(owner) }
      if name == "named-data" { labels[Label.volume] = "named" }
      return ["id": .string(name), "configuration": ["labels": .object(labels)]]
    }
    try Value.array(volumes).json().write(
      to: fixture.directory.appendingPathComponent("volumes.json"), atomically: true,
      encoding: .utf8)
    try fixture.writeProject(service)
    _ = try fixture.takeActions()

    let command = ["up", "-d", "--remove-orphans"]
    if interrupted {
      let failure = fixture.directory.appendingPathComponent("reject-detached-delete")
      try Data().write(to: failure)
      defer { try? FileManager.default.removeItem(at: failure) }
      let failed = try fixture.invoke(command)
      try #require(failed.status != 0 && failed.error.contains("fixture-secret-marker"))
      #expect(try fixture.containerIDs().contains(id))
      _ = try fixture.takeActions()
    }
    try fixture.succeeds(command)
    #expect(try fixture.containerIDs() == ["foreign-container", "lifecycle-db-1"])
    let expected =
      (state == "running" && !interrupted ? ["stop \(id)"] : [])
      + ["delete \(id)", "volume delete job-data"]
    #expect(try fixture.takeActions() == expected)
    let down = try fixture.invoke(["--dry-run", "down"])
    #expect(down.status == 0 && !down.error.contains("remove schedule"))
    try fixture.succeeds(["up", "-d", "--remove-orphans"])
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func recreatingADependencyRestartsOnlyTheConsumersThatOptIn() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on:
            db: {condition: service_started, restart: true}
          pre_stop: [{command: [prepare]}]
        client:
          image: alpine:web
          network_mode: none
          depends_on: [db]
      """)
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try fixture.setDigest("sha256:" + String(repeating: "2", count: 64), for: "db")
    try fixture.succeeds(["up", "-d", "--no-recreate"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d"])
    #expect(
      try fixture.takeActions() == [
        "exec lifecycle-web-1 prepare", "stop lifecycle-web-1", "stop lifecycle-db-1",
        "delete lifecycle-db-1", "create lifecycle-db-1", "start lifecycle-db-1",
        "start lifecycle-web-1",
      ])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d", "--force-recreate", "--no-deps", "db"])
    #expect(try fixture.takeActions().allSatisfy { $0.hasSuffix("lifecycle-db-1") })
  }

  @Test func refreshUsesOnlyConfirmedPullsForTheSameImageAndDigest() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, pull_policy: every_1w2d3h}
        web: {image: 'alpine:web', network_mode: none, pull_policy: daily}
      """)
    try fixture.succeeds(["--dry-run", "up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["pull", "db"])
    try fixture.succeeds(["up", "-d"])
    #expect(
      try fixture.takeActions().filter { $0.hasPrefix("pull ") } == [
        "pull alpine:db", "pull alpine:web",
      ])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.setDigest("sha256:" + String(repeating: "2", count: 64), for: "db")
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().filter { $0.hasPrefix("pull ") } == ["pull alpine:db"])
    try fixture.succeeds(["pull", "web"])
    #expect(try fixture.takeActions() == ["pull alpine:web"])
  }

  @Test func shortRefreshWindowExpiresAndNeverOverridesTheSchedule() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: none
          pull_policy: refresh
          pull_refresh_after: 1ns
      """)
    try fixture.succeeds(["up", "-d", "--pull", "never"])
    #expect(try fixture.takeActions() == ["create lifecycle-web-1", "start lifecycle-web-1"])
    try fixture.succeeds(["up", "-d"])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions() == ["pull alpine:web", "pull alpine:web"])
  }

  @Test func detachedFailuresRetryAndWaitReturnsTheFinalExit() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, restart: 'on-failure:2'}
      """)
    try fixture.succeeds(["create"])
    try fixture.succeeds(["-p", "lifecycle", "start", "db"])
    let result = try fixture.invoke(["wait", "db"])
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-db-1", "start lifecycle-db-1", "start lifecycle-db-1",
        "start lifecycle-db-1",
      ])
    try fixture.succeeds(["down"])
  }

  @Test(arguments: ["healthy", "unhealthy", "timeout", "omitted", "detached"])
  func upWaitStreamsSelectedStartupOutput(mode: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    try fixture.prepareWaitLogs(fails: mode == "unhealthy", gatedService: "db")

    let omitted = mode == "omitted" ? ["--no-attach", "web"] : []
    let detached = mode == "detached" ? ["-d"] : []
    let timeout = mode == "timeout" ? "2" : "10"
    let run = try fixture.launch(
      ["up", "--wait", "--wait-timeout", timeout, "--no-log-prefix"] + omitted + detached)
    defer {
      if run.child.isRunning {
        try? fixture.releaseWaitReadiness()
        _ = try? fixture.result(run)
      }
    }
    if mode == "healthy" || mode == "omitted" {
      try #require(fixture.waitForOutput("boot lifecycle-db-1", timeout: .seconds(5)))
      #expect(run.child.isRunning)
      if mode == "healthy" {
        try #require(fixture.waitForOutput("boot lifecycle-web-1", timeout: .seconds(5)))
      }
      try fixture.releaseWaitReadiness()
    } else if mode == "detached" {
      try fixture.releaseWaitReadiness()
    }
    let result = try fixture.result(run)
    let failed = ["unhealthy", "timeout"].contains(mode)
    #expect(result.status == (failed ? 1 : 0), Comment(rawValue: result.error))
    #expect(result.output.contains("boot lifecycle-db-1") == (mode != "detached"))
    #expect(result.error.contains("diagnostic lifecycle-db-1") == (mode != "detached"))
    if mode == "healthy" || mode == "omitted" || mode == "detached" {
      #expect(result.output.contains("boot lifecycle-web-1") == (mode == "healthy"))
    }
    if mode == "unhealthy" {
      #expect(
        result.error.contains(
          "container lifecycle-db-1 is unhealthy: health check exited with status 1"))
    }
    if mode == "timeout" { #expect(result.error.contains("application not healthy after 2s")) }

    let inventory = try fixture.invoke(["ps", "--format", "json"])
    try #require(inventory.status == 0, Comment(rawValue: inventory.error))
    let rows = try inventory.output.split(whereSeparator: \.isNewline).map {
      try Value.parseJSON(String($0))
    }
    #expect(rows.contains { $0["Service"] == "db" && $0["State"] == "running" })
    if !failed {
      #expect(rows.contains { $0["Service"] == "web" && $0["State"] == "running" })
    }
    let history = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(history.status == 0 && history.output.contains("boot lifecycle-db-1"))
  }

  @Test func upWaitFollowsAnExistingReplicaAndStartsAnExistingStoppedReplica() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    try fixture.prepareWaitLogs(gatedService: "web")
    try fixture.succeeds(["create"])
    try fixture.succeeds(["up", "-d", "--wait", "--wait-timeout", "5", "db"])
    let old = try fixture.invoke(["logs", "db"])
    try #require(old.status == 0 && old.output.contains("boot lifecycle-db-1"))

    let run = try fixture.launch(["up", "--wait", "--wait-timeout", "10"])
    defer {
      if run.child.isRunning {
        try? fixture.releaseWaitReadiness()
        _ = try? fixture.result(run)
      }
    }
    try #require(fixture.waitForOutput("boot lifecycle-web-1", timeout: .seconds(5)))
    let channel = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json.release")
    let fd = open(channel.path, O_WRONLY | O_NONBLOCK)
    try #require(fd >= 0)
    let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try writer.write(contentsOf: Data("live-after-attachment\n".utf8))
    try #require(fixture.waitForOutput("live-after-attachment", timeout: .seconds(5)))
    #expect(run.child.isRunning)
    try fixture.releaseWaitReadiness()

    let result = try fixture.result(run)
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.contains("db-1") && result.output.contains("live-after-attachment"))
    #expect(!result.output.contains("boot lifecycle-db-1"))
    #expect(!result.error.contains("diagnostic lifecycle-db-1"))
    #expect(result.output.contains("boot lifecycle-web-1"))
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "running")
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "running")
  }

  @Test func upWaitDoesNotStreamReplicasRemovedDuringScaleDown() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    try fixture.prepareWaitLogs(gatedService: "web")
    try fixture.succeeds(["up", "-d", "--scale", "db=2", "db"])
    let gatePath = fixture.directory.appendingPathComponent("scale-stop-gate")
    try #require(mkfifo(gatePath.path, 0o600) == 0)
    let fd = open(gatePath.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    let gate = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? FileManager.default.removeItem(at: gatePath) }

    let history = try fixture.launch(
      ["logs", "--follow", "--index", "2", "db"], capture: "retiring-")
    defer {
      if history.child.isRunning { _ = try? fixture.result(history, timeout: .seconds(3)) }
    }
    let run = try fixture.launch(
      ["up", "--wait", "--wait-timeout", "5", "--scale", "db=1", "--no-log-prefix", "db"])
    defer {
      if run.child.isRunning {
        try? gate.write(contentsOf: Data("release\n".utf8))
        _ = try? fixture.result(run)
      }
    }
    _ = try fixture.waitForAction(prefix: "retiring lifecycle-db-2")
    try #require(
      fixture.waitForOutput("retiring output", file: "retiring-output", timeout: .seconds(4)))
    try gate.write(contentsOf: Data("release\n".utf8))

    let result = try fixture.result(run)
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(!result.output.contains("retiring output"))
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
  }

  @Test(arguments: ["ready", "cancel", "stop"])
  func upWaitRelaysNativeLogThroughItsTerminalOffset(_ outcome: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let log = try fixture.prepareNativeWaitLog()
    let writer = try FileHandle(forWritingTo: log)
    defer { try? writer.close() }
    _ = try writer.seekToEnd()

    let gatePath = fixture.directory.appendingPathComponent("native-log-gate")
    try #require(mkfifo(gatePath.path, 0o600) == 0)
    let fd = open(gatePath.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    let gate = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let run = try fixture.launch(["up", "--wait", "--wait-timeout", "15", "--no-attach", "web"])
    defer {
      if run.child.isRunning {
        try? fixture.releaseWaitReadiness()
        _ = try? fixture.result(run, timeout: .seconds(8))
      }
    }

    try #require(
      fixture.waitForOutput(
        "Container lifecycle-web-1 Waiting", file: "diagnostics",
        timeout: .seconds(5)))
    let first = Data("live native output\n".utf8)
    try writer.write(contentsOf: first)
    try gate.write(contentsOf: first)
    try #require(fixture.waitForOutput("live native output", timeout: .seconds(5)))
    #expect(run.child.isRunning)
    if outcome == "stop" {
      var stopped = try fixture.record("lifecycle-db-1")
      stopped["status"]["state"] = "stopped"
      let record = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json")
      try Data(stopped.json().utf8).write(to: record, options: .atomic)
    }
    try writer.write(contentsOf: Data("terminal native output".utf8))
    if outcome == "cancel" {
      try #require(kill(run.child.processIdentifier, SIGTERM) == 0)
    } else {
      try fixture.releaseWaitReadiness()
    }

    let result = try fixture.result(run, timeout: .seconds(8))
    let expected: Int32 = outcome == "cancel" ? 130 : (outcome == "stop" ? 1 : 0)
    #expect(result.status == expected, Comment(rawValue: result.error))
    #expect(result.output == "db-1  | live native output\ndb-1  | terminal native output\n")
  }

  @Test func upWaitSkipsAReplacementEnrolledByItsPredecessorsName() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let log = try fixture.prepareNativeWaitLog()
    var replacement = try fixture.record("lifecycle-db-1")
    replacement["configuration"]["creationDate"] = "2026-01-02T00:00:00Z"
    try Data("replacement history\n".utf8).write(
      to: fixture.directory.appendingPathComponent("replacement-native-log"))
    try Data(replacement.json().utf8).write(
      to: fixture.directory.appendingPathComponent("replacement-native-record"))

    let run = try fixture.launch(["up", "--wait", "--wait-timeout", "15", "--no-attach", "web"])
    defer {
      if run.child.isRunning {
        try? fixture.releaseWaitReadiness()
        _ = try? fixture.result(run, timeout: .seconds(8))
      }
    }
    try #require(
      fixture.waitForOutput(
        "Container lifecycle-web-1 Waiting", file: "diagnostics", timeout: .seconds(5)))
    let writer = try FileHandle(forWritingTo: log)
    defer { try? writer.close() }
    _ = try writer.seekToEnd()
    try writer.write(contentsOf: Data("from replacement at enrollment\n".utf8))
    try fixture.releaseWaitReadiness()

    let result = try fixture.result(run, timeout: .seconds(8))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.isEmpty)
    #expect(try fixture.record("lifecycle-db-1") == replacement)
  }

  @Test(arguments: ["restart", "same-second restart", "replaced inode"])
  func upWaitKeepsNativePartialLinesBoundToTheEnrolledStart(_ change: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    let log = try fixture.prepareNativeWaitLog()
    let writer = try FileHandle(forWritingTo: log)
    defer { try? writer.close() }
    _ = try writer.seekToEnd()
    let run = try fixture.launch(["up", "--wait", "--wait-timeout", "15", "--no-attach", "web"])
    defer {
      if run.child.isRunning {
        try? fixture.releaseWaitReadiness()
        _ = try? fixture.result(run, timeout: .seconds(8))
      }
    }
    try #require(
      fixture.waitForOutput(
        "Container lifecycle-web-1 Waiting", file: "diagnostics", timeout: .seconds(5)))
    let first = "live before change\nold partial"
    try writer.write(contentsOf: Data(first.utf8))
    try #require(fixture.waitForOutput("live before change", timeout: .seconds(5)))
    switch change {
    case "restart":
      var record = try fixture.record("lifecycle-db-1")
      record["status"]["startedDate"] = "2026-01-01T02:00:00Z"
      try Data(record.json().utf8).write(
        to: fixture.directory.appendingPathComponent("records/lifecycle-db-1.json"),
        options: .atomic)
      try writer.truncate(atOffset: 0)
      try writer.seek(toOffset: 0)
      try writer.write(
        contentsOf: Data(("older history\n" + first + " from restarted guest\n").utf8))
    case "same-second restart":
      try writer.truncate(atOffset: 0)
      try writer.seek(toOffset: 0)
      try writer.write(
        contentsOf: Data("different history and enough new bytes to pass the old offset\n".utf8))
    default:
      try FileManager.default.moveItem(
        at: log, to: fixture.directory.appendingPathComponent("old-log"))
      try Data("new inode output\n".utf8).write(to: log)
      try writer.write(contentsOf: Data(" from displaced inode\n".utf8))
    }
    try fixture.releaseWaitReadiness()

    let result = try fixture.result(run, timeout: .seconds(8))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "db-1  | live before change\ndb-1  | old partial\n")
  }

  @Test(arguments: [SIGINT, SIGTERM])
  func upWaitInterruptionStopsOnlyTheSelectedService(_ signal: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { try? fixture.succeeds(["down"]) }
    try fixture.prepareWaitLogs(gatedService: "db")
    try fixture.succeeds(["up", "-d", "web"])
    let run = try fixture.launch(["up", "--wait", "--wait-timeout", "20", "db"])
    defer {
      if run.child.isRunning {
        try? fixture.releaseWaitReadiness()
        _ = try? fixture.result(run)
      }
    }
    try #require(fixture.waitForOutput("boot lifecycle-db-1", timeout: .seconds(6)))
    try #require(kill(run.child.processIdentifier, signal) == 0)
    let result = try fixture.result(run, timeout: .seconds(8))
    #expect(result.status == 130, Comment(rawValue: result.error))
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "running")
  }

  @Test func upWaitRejectsExplicitAttachment() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["up", "--wait", "--attach", "db"])
    #expect(result.status == 1)
    #expect(result.error.contains("--wait cannot be combined"))
    #expect(try fixture.containerIDs().isEmpty)
  }

  @Test(arguments: ["inherit", "override", "disable", "none", "unhealthy"])
  func imageHealthcheckControlsUpWaitAndDependencies(mode: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let test: Value =
      mode == "unhealthy" ? ["CMD", "failing-probe"] : ["CMD-SHELL", "image-probe"]
    try fixture.putImageHealthcheck(test)
    let fields = [
      "inherit": "{interval: 10ms}",
      "override": "{test: [CMD, overriding-probe]}",
      "disable": "{disable: true}",
      "none": "{test: [NONE]}",
      "unhealthy": "{}",
    ]
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: \(try #require(fields[mode]))
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
      """)
    let first = try fixture.invoke(["up", "--wait", "--wait-timeout", "5", "db"])
    let disabled = mode == "disable" || mode == "none"
    #expect(first.status == (mode == "unhealthy" ? 1 : 0), Comment(rawValue: first.error))
    let rows = try fixture.invoke(["ps", "--format", "json", "db"])
    let row = try Value.parseJSON(rows.output)
    #expect(
      row["Health"] == .string(disabled ? "" : (mode == "unhealthy" ? "unhealthy" : "healthy")))
    let dependent = try fixture.invoke(["up", "-d", "web"])
    #expect(dependent.status == (disabled || mode == "unhealthy" ? 1 : 0))
    if disabled { #expect(dependent.error.contains("has no healthcheck configured")) }
    if mode == "unhealthy" {
      for diagnostic in [first.error, dependent.error] {
        #expect(diagnostic.contains("container lifecycle-db-1 is unhealthy"))
        #expect(diagnostic.contains("health check exited with status 17: database unavailable"))
      }
    }
    let log = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(log.status == 0 && log.output == "service output\n")
    #expect(!first.error.contains("private probe output"))
    #expect(!dependent.error.contains("private probe output"))
    let probes = try fixture.takeActions().filter { $0.hasPrefix("probe ") }
    if disabled {
      #expect(probes.isEmpty)
    } else {
      let command =
        mode == "override"
        ? "overriding-probe"
        : (mode == "unhealthy" ? "failing-probe" : "/bin/ash -c image-probe")
      #expect(!probes.isEmpty)
      #expect(Set(probes) == ["probe \(command)"])
    }
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [("a", "z", 1), ("z", "a", 1), ("a", "z", 4), ("z", "a", 4)])
  func sharedHealthWaitKeepsOptionalEdgesDistinct(
    _ optional: String, _ required: String, _ parallel: Int
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "failing-probe"])
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        \(optional):
          image: alpine:web
          network_mode: none
          scale: 2
          depends_on: {db: {condition: service_healthy, required: false}}
        \(required):
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
        indirect:
          image: alpine:web
          network_mode: none
          depends_on: [\(optional)]
        direct:
          image: alpine:web
          network_mode: none
          depends_on: [\(required)]
      """)
    defer { try? fixture.succeeds(["down"]) }
    let root = ["--progress=json", "--parallel", String(parallel)]
    let condition = #"condition "service_healthy" of service "db""#
    for command in [["up", "-d"], ["start"]] {
      let result = try fixture.invoke(root + command)
      try #require(result.status == 1, Comment(rawValue: result.error))
      let rows = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
      #expect(rows.filter { $0["text"] == "Waiting" }.count == 1)
      let warnings = rows.filter { $0["status"] == "Warning" }
      #expect(warnings.map { $0["id"].string } == ["Service \(optional)"])
      #expect(warnings.first?["text"].string?.contains("the run was interrupted") == true)
      let interrupted = "interrupted by the unmet \(condition)"
      for (name, reason) in [
        ("\(optional)-1", interrupted), ("\(optional)-2", interrupted), ("indirect-1", interrupted),
        ("\(required)-1", "\(condition) not met"), ("direct-1", "\(condition) not met"),
      ] {
        let id = "lifecycle-\(name)"
        #expect(try fixture.record(id)["status"]["state"] == "stopped")
        let interrupted = rows.filter {
          $0["id"].string == "Container \(id)" && $0["status"] == "Error"
        }
        #expect(interrupted.map { $0["text"].string } == ["not started: \(reason)"])
      }
      let starts = try fixture.takeActions().filter { $0.hasPrefix("start ") }
      #expect(starts == (command.first == "up" ? ["start lifecycle-db-1"] : []))
    }
    let optionalOnly = try fixture.invoke(root + ["up", "-d", "indirect"])
    try #require(optionalOnly.status == 0, Comment(rawValue: optionalOnly.error))
    let events = try optionalOnly.error.split(separator: "\n").map {
      try Value.parseJSON(String($0))
    }
    #expect(events.filter { $0["status"] == "Warning" }.count == 1)
    #expect(try fixture.record("lifecycle-indirect-1")["status"]["state"] == "running")
    #expect(try fixture.record("lifecycle-\(optional)-2")["status"]["state"] == "running")
    #expect(try fixture.record("lifecycle-\(required)-1")["status"]["state"] == "stopped")
  }

  @Test(arguments: ["service_healthy", "service_completed_successfully"], [true, false])
  func dependencyWaitTimeoutDoesNotRequireWaitFlag(_ condition: String, _ required: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "failing-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {start_period: 5m, interval: 1s}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: \(condition), required: \(required)}}
      """)
    defer { try? fixture.succeeds(["down"]) }
    try fixture.succeeds(["create"])
    for command in [["up", "-d"], ["start"]] {
      if !required { try fixture.succeeds(["stop", "web"]) }
      let launched = try fixture.launch(command + ["--wait-timeout", "1"])
      let result = try fixture.result(launched, timeout: .seconds(7))
      #expect(result.status == (required ? 1 : 0), Comment(rawValue: result.error))
      #expect(
        result.error.contains(required ? "timeout waiting for dependencies" : "before the timeout"))
      let state = try fixture.record("lifecycle-web-1")["status"]["state"].string
      #expect(state == (required ? "stopped" : "running"))
    }
  }

  @Test(arguments: [["up"], ["start"]], [false, true])
  func finalReadinessRequiresOptionalJobsToFinish(_ command: [String], _ failed: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    if failed { try fixture.exitOnStart() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_completed_successfully, required: false}}
      """)
    defer { try? fixture.succeeds(["down"]) }
    if command == ["start"] { try fixture.succeeds(["create"]) }
    let run = try fixture.launch(command + ["--wait", "--wait-timeout", "1", "web"])
    let result = try fixture.result(run, timeout: .seconds(8))
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(
      result.error.contains(
        failed
          ? #"service "db" didn't complete successfully: exit 37"#
          : "application not healthy after 1s"),
      Comment(rawValue: result.error))
    #expect(try fixture.takeActions().contains("start lifecycle-web-1"))
  }

  @Test(arguments: [false, true])
  func aBlockedInventoryCannotExtendTheDependencyDeadline(_ initial: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "failing-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {start_period: 2m, interval: 1s}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
      """)
    defer { try? fixture.succeeds(["down"]) }
    let fifo = fixture.directory.appendingPathComponent("inventory-gate")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    defer { closeFixturePipe(fifo) }
    let event = initial ? "Started" : "Waiting"
    try "Container lifecycle-db-1 \(event)".write(
      to: fixture.directory.appendingPathComponent("inventory-progress"), atomically: true,
      encoding: .utf8)
    let run = try fixture.launch(["--progress", "plain", "up", "-d", "--wait-timeout", "2"])
    try String(run.child.processIdentifier).write(
      to: fixture.directory.appendingPathComponent("waiting-client"), atomically: true,
      encoding: .utf8)
    let result = try fixture.result(run, timeout: .seconds(7))
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(
      result.error.contains("timeout waiting for dependencies"), Comment(rawValue: result.error))
    let worker = try String(
      contentsOf: fixture.directory.appendingPathComponent("inventory-worker"), encoding: .utf8)
    let pid = try #require(pid_t(worker))
    try #require(pid > 1)
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
  }

  @Test(arguments: ["up", "start"])
  func aBlockedInitialInventoryCannotExtendFinalReadiness(_ command: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none}}")
    defer { try? fixture.succeeds(["down"]) }
    if command == "start" { try fixture.succeeds(["create"]) }

    let fifo = fixture.directory.appendingPathComponent("inventory-gate")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    defer { closeFixturePipe(fifo) }
    try "Container lifecycle-db-1 Started".write(
      to: fixture.directory.appendingPathComponent("inventory-progress"), atomically: true,
      encoding: .utf8)
    let run = try fixture.launch(["--progress", "plain", command, "--wait", "--wait-timeout", "2"])
    try String(run.child.processIdentifier).write(
      to: fixture.directory.appendingPathComponent("waiting-client"), atomically: true,
      encoding: .utf8)

    let result = try fixture.result(run, timeout: .seconds(7))
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(
      result.error.contains("application not healthy after 2s"), Comment(rawValue: result.error))
    let worker = try String(
      contentsOf: fixture.directory.appendingPathComponent("inventory-worker"), encoding: .utf8)
    let pid = try #require(pid_t(worker))
    try #require(pid > 1)
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "running")
  }

  @Test(arguments: [true, false])
  func failedCompletionSharesTheWaitWithoutStartingRequiredConsumers(_ strict: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        app:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_completed_successfully, required: false}}
        worker:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_completed_successfully}}
      """)
    defer { try? fixture.succeeds(["down"]) }
    let args = ["--progress=json", "up", "-d"] + (strict ? [] : ["app"])
    let result = try fixture.invoke(args)
    #expect(result.status == (strict ? 1 : 0), Comment(rawValue: result.error))
    let rows = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(rows.filter { $0["text"] == "Waiting" }.count == 1)
    let starts = try fixture.takeActions().filter { $0.hasPrefix("start ") }
    #expect(starts == ["start lifecycle-db-1"] + (strict ? [] : ["start lifecycle-app-1"]))
    if strict {
      #expect(
        rows.last?["message"].string == #"service "db" didn't complete successfully: exit 37"#)
      #expect(rows.contains { $0["id"] == "Container lifecycle-app-1" && $0["status"] == "Error" })
      #expect(
        rows.contains { $0["id"] == "Container lifecycle-worker-1" && $0["status"] == "Error" })
    } else {
      #expect(
        rows.contains {
          $0["status"] == "Warning" && $0["text"].string?.contains("exit 37") == true
        })
    }
  }

  @Test(arguments: [["up", "-d"], ["start"]])
  func aRequiredHealthFailureIsReportedWhileAnotherDependencyIsStarting(
    _ command: [String]
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "failing-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {start_period: 5m, interval: 1s}
        zbad:
          image: alpine:web
          network_mode: none
          healthcheck: {disable: true}
        web:
          image: alpine:web
          network_mode: none
          depends_on:
            db: {condition: service_healthy}
            zbad: {condition: service_healthy}
      """)
    defer { try? fixture.succeeds(["down"]) }
    if command == ["start"] { try fixture.succeeds(["create"]) }

    let result = try fixture.invoke(["--parallel", "1"] + command + ["--wait-timeout", "3"])
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains("lifecycle-zbad-1"))
    #expect(result.error.contains("no healthcheck"))
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
  }

  @Test(arguments: [["up", "-d"], ["start"]])
  func healthWaitDoesNotTakeTheOnlyStartSlot(_ command: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "peer-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {start_period: 2m, start_interval: 100ms}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
        zpeer: {image: 'alpine:web', network_mode: none}
      """)
    defer { try? fixture.succeeds(["down"]) }
    if command == ["start"] { try fixture.succeeds(["create"]) }
    try fixture.succeeds(["--parallel", "1"] + command + ["--wait-timeout", "5"])
    let starts = try fixture.takeActions().filter { $0.hasPrefix("start ") }
    #expect(starts == ["start lifecycle-db-1", "start lifecycle-zpeer-1", "start lifecycle-web-1"])
  }

  @Test func runCompletionChainLetsAnIndependentDependencyReleaseTheFirstJob() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_completed_successfully}}
        zpeer: {image: 'alpine:web', network_mode: none}
        app:
          image: alpine:web
          network_mode: none
          depends_on:
            web: {condition: service_completed_successfully}
            zpeer: {condition: service_started}
      """)
    let fifo = fixture.directory.appendingPathComponent("run-completion-gate")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let fd = open(fifo.path, O_RDWR | O_CLOEXEC)
    try #require(fd >= 0)
    defer { close(fd) }

    try fixture.succeeds([
      "--parallel", "1", "run", "--rm", "-T", "--name", "gate-oneoff", "app", "true",
    ])
    let actions = try fixture.takeActions()
    let starts = actions.filter { $0.hasPrefix("start ") }
    #expect(
      starts.sorted() == [
        "start lifecycle-db-1", "start lifecycle-web-1", "start lifecycle-zpeer-1",
      ])
    #expect(
      actions.filter {
        $0.hasPrefix("complete ") || $0.hasPrefix("run ")
          || $0 == "start lifecycle-web-1" || $0 == "start lifecycle-zpeer-1"
      } == [
        "start lifecycle-zpeer-1", "complete lifecycle-db-1", "start lifecycle-web-1",
        "complete lifecycle-web-1", "run gate-oneoff true",
      ])
  }

  @Test(arguments: [false, true])
  func upEvaluatesZeroScaleDependenciesUnlessDeployDisablesTheVisit(_ deploy: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let replicas = deploy ? "deploy: {replicas: 0}" : "scale: 0"
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          \(replicas)
          depends_on: {db: {condition: service_healthy}}
      """)
    let result = try fixture.invoke(["up", "-d"])
    if deploy {
      #expect(result.status == 0, Comment(rawValue: result.error))
    } else {
      #expect(result.status == 1)
      #expect(result.error.contains("container lifecycle-db-1 has no healthcheck configured"))
    }
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
  }

  @Test func requiredGateFailureCancelsAnInFlightAttachedStart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
        zpeer: {image: 'alpine:web', network_mode: none}
        zuser:
          image: alpine:web
          network_mode: none
          depends_on: {zpeer: {condition: service_completed_successfully}}
      """)
    let notice = fixture.directory.appendingPathComponent("phase-start-notice")
    let gate = fixture.directory.appendingPathComponent("phase-start-gate")
    try #require(mkfifo(notice.path, 0o600) == 0)
    try #require(mkfifo(gate.path, 0o600) == 0)
    let fd = open(notice.path, O_RDWR | O_CLOEXEC)
    try #require(fd >= 0)
    defer { close(fd) }

    let result = try fixture.invoke(["--parallel", "2", "up", "-d"])
    #expect(result.status == 1)
    #expect(result.error.contains("container lifecycle-db-1 has no healthcheck configured"))
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-zuser-1")["status"]["state"] == "stopped")
    let actions = try fixture.takeActions()
    #expect(actions.contains("blocked launch entered"))
    #expect(!actions.contains("blocked launch reached its own deadline"))
  }

  @Test(arguments: [false, true], [false, true])
  func gateFailureCancelsADetachedNativeStart(_ staged: Bool, _ required: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy, required: \(required)}}
        zpeer: {image: 'alpine:web', network_mode: none}
      """)
    try fixture.succeeds(["create"])
    let settings = try fixture.managedOutputFiles().filter {
      $0.lastPathComponent == "service.json"
    }
    try #require(settings.count == 3)
    for file in settings { try FileManager.default.removeItem(at: file) }

    let notice = fixture.directory.appendingPathComponent("phase-start-notice")
    let gate = fixture.directory.appendingPathComponent("phase-start-gate")
    try #require(mkfifo(notice.path, 0o600) == 0)
    try #require(mkfifo(gate.path, 0o600) == 0)
    let fd = open(notice.path, O_RDWR | O_CLOEXEC)
    try #require(fd >= 0)
    defer { close(fd) }

    let command = staged ? ["start"] : ["up", "-d"]
    let result = try fixture.invoke(["--parallel", "2"] + command)
    #expect(result.status == (required ? 1 : 0), Comment(rawValue: result.error))
    #expect(result.error.contains("container lifecycle-db-1 has no healthcheck configured"))
    let expectedState: Value = required ? "stopped" : "running"
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == expectedState)
    #expect(try fixture.record("lifecycle-zpeer-1")["status"]["state"] == expectedState)
    let actions = try fixture.takeActions()
    #expect(actions.contains("blocked launch entered"))
    #expect(!actions.contains("blocked launch reached its own deadline"))
  }

  @Test func upForceRecreateCreatesEveryReplacementBeforeStartingServices() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_started}}
        zpeer: {image: 'alpine:web', network_mode: none}
      """)
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try Data().write(to: fixture.directory.appendingPathComponent("trace-replacement-creation"))

    try fixture.succeeds(["--parallel", "2", "up", "-d", "--force-recreate"])
    let ids = ["lifecycle-db-1", "lifecycle-web-1", "lifecycle-zpeer-1"]
    let actions = try fixture.takeActions()
    #expect(actions.filter { $0.hasPrefix("delete ") }.sorted() == ids.map { "delete \($0)" })
    let phases = actions.filter { $0.hasPrefix("created ") || $0.hasPrefix("start ") }
    #expect(phases.prefix(ids.count).sorted() == ids.map { "created \($0)" })
    let starts = phases.dropFirst(ids.count)
    #expect(starts.sorted() == ids.map { "start \($0)" })
    #expect(
      starts.filter { $0 != "start lifecycle-zpeer-1" }
        == ["start lifecycle-db-1", "start lifecycle-web-1"])
  }

  @Test(arguments: [["up", "-d"], ["start"]])
  func unrelatedProviderDoesNotLetHealthWaitTakeTheOnlyStartSlot(_ command: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let provider = fixture.directory.appendingPathComponent("docker-fixture")
    try #"""
    #!/bin/sh
    set -eu
    [ "$1" = compose ] || exit 91
    if [ "$2" = metadata ]; then
      printf '%s\n' '{"up":{},"down":{}}'
      exit 0
    fi
    [ "$2" = --project-name=lifecycle ] && [ "$4" = providerstore ] || exit 92
    printf 'provider %s %s\n' "$3" "$4" >>"$HOME/actions"
    case "$3" in
      up) printf '%s\n' '{"type":"setenv","message":"URL=provider-endpoint"}' ;;
      down) ;;
      *) exit 93 ;;
    esac
    """#.write(to: provider, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: provider.path)
    let executables: Value = ["fixture": .string(provider.path)]
    let environment = ["COMPOSE_PROVIDER_EXECUTABLES": try executables.json()]

    try fixture.putImageHealthcheck(["CMD", "peer-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {start_period: 2m, start_interval: 100ms}
        providerstore: {provider: {type: fixture}}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
        provideruser:
          image: alpine:web
          network_mode: none
          depends_on: [providerstore]
        zpeer: {image: 'alpine:web', network_mode: none}
      """)
    defer { try? fixture.succeeds(["down"], environment: environment) }

    let root = ["--parallel", "1"]
    var setupActions: [String] = []
    if command == ["start"] {
      try fixture.succeeds(root + ["create"], environment: environment)
      setupActions = try fixture.takeActions()
    }
    let result = try fixture.invoke(
      root + command + ["--wait-timeout", "5"], environment: environment)
    let actions = try fixture.takeActions()
    let starts = actions.filter { $0.hasPrefix("start ") && $0 != "start lifecycle-provideruser-1" }
    #expect(starts == ["start lifecycle-db-1", "start lifecycle-zpeer-1", "start lifecycle-web-1"])
    #expect(actions.contains("start lifecycle-provideruser-1"))

    let provisioning = (setupActions + actions).filter {
      ["provider up providerstore", "create lifecycle-provideruser-1"].contains($0)
    }
    #expect(provisioning == ["provider up providerstore", "create lifecycle-provideruser-1"])
    let consumer = try fixture.record("lifecycle-provideruser-1")
    #expect(
      consumer["configuration"]["initProcess"]["environment"] == [
        "PROVIDERSTORE_URL=provider-endpoint"
      ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let peer = try fixture.record("lifecycle-zpeer-1")
    #expect(peer["configuration"]["initProcess"]["environment"].isNull)
  }

  @Test func rechecksHealthyReplicasWhileOtherReplicasAreStarting() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "replica-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          scale: 2
          healthcheck: {start_period: 2m, start_interval: 100ms, interval: 100ms, retries: 1}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
      """)
    defer { try? fixture.succeeds(["down"]) }
    let run = try fixture.launch(["--progress", "plain", "up", "-d", "--wait-timeout", "6"])
    try #require(fixture.waitForOutput("Container lifecycle-db-2 Waiting", file: "diagnostics"))
    try #require(fixture.waitForOutput("first replica healthy", file: "actions"))
    try Data().write(to: fixture.directory.appendingPathComponent("degrade-replica"))
    let result = try fixture.result(run, timeout: .seconds(9))
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains("container lifecycle-db-1 is unhealthy"))
    #expect(result.error.contains("replica lost readiness"))
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
  }

  @Test func aLaterFailedReplicaAbortsCompletionWhileTheFirstReplicaIsRunning() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, scale: 2}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_completed_successfully}}
      """)
    try Data().write(to: fixture.directory.appendingPathComponent("release-db-from-web"))
    defer { try? fixture.succeeds(["down"]) }
    let up = try fixture.launch(["--progress", "plain", "up", "-d", "--wait-timeout", "4"])
    try #require(fixture.waitForOutput("Container lifecycle-db-1 Waiting", file: "diagnostics"))
    let path = fixture.directory.appendingPathComponent("records/lifecycle-db-2.json.release")
    let fd = open(path.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: Data("37\n".utf8))
    try handle.close()

    let result = try fixture.result(up, timeout: .seconds(8))
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains(#"service "db" didn't complete successfully: exit 37"#))
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "running")
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
  }

  @Test func healthDiagnosticsFollowTheLatestProbeAndStayOutOfLogsAndEvents() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "changing-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          environment: {DB_PASSWORD: sample-credential}
          healthcheck: {interval: 100ms}
      """)
    func phase(_ name: String) throws {
      try name.write(
        to: fixture.directory.appendingPathComponent("probe-phase"), atomically: true,
        encoding: .utf8)
    }
    let wait = ["up", "--wait", "--wait-timeout", "10", "db"]
    try phase("initial")
    let first = try fixture.invoke(wait)
    try #require(first.status == 1 && first.error.contains("initial failure"))
    try phase("second")
    _ = try fixture.waitForAction(prefix: "repeat second")
    let second = try fixture.invoke(wait)
    #expect(second.status == 1)
    #expect(second.error.contains("second failure [redacted]"))
    #expect(!second.error.contains("initial failure"))
    #expect(!second.error.contains("sample-credential"))
    #expect(!second.error.contains("\u{1B}"))
    let ps = try fixture.invoke(["ps", "--format", "json", "db"])
    #expect(try Value.parseJSON(ps.output)["Health"] == "unhealthy")
    #expect(!ps.output.contains("second failure"))
    try phase("ready")
    _ = try fixture.waitForAction(prefix: "repeat ready")
    let ready = try fixture.invoke(wait)
    #expect(ready.status == 0, Comment(rawValue: ready.error))
    #expect(!ready.error.contains("private probe output"))
    try phase("final")
    _ = try fixture.waitForAction(prefix: "repeat final")
    let final = try fixture.invoke(wait)
    #expect(final.status == 1 && final.error.contains("final failure"))
    #expect(!final.error.contains("second failure"))
    let log = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(log.status == 0 && log.output == "service output\n")
    let events = try fixture.invoke(["events", "--json", "--since=1h", "--until=-1s", "db"])
    #expect(events.status == 0)
    #expect(!events.output.contains("failure"))
    #expect(!events.output.contains("sample-credential"))
    let transitions = try events.output.split(separator: "\n").compactMap {
      try Value.parseJSON(String($0))["action"].string
    }.filter { $0.hasPrefix("health_status:") }
    #expect(
      transitions == [
        "health_status: starting", "health_status: unhealthy", "health_status: healthy",
        "health_status: unhealthy",
      ])
    try fixture.succeeds(["down"])
  }

  @Test(arguments: ["silent", "large", "timeout", "long-line"])
  func failedHealthProbeReportsBoundedDiagnosticsInJSON(_ mode: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", .string("\(mode)-probe")])
    if mode == "timeout" {
      let gate = fixture.directory.appendingPathComponent("probe-gate")
      try #require(mkfifo(gate.path, 0o600) == 0)
    }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {interval: 100ms, timeout: \(mode == "timeout" ? "250ms" : "5s")}
      """)
    let result = try fixture.invoke([
      "--progress", "json", "up", "--wait", "--wait-timeout", "10", "db",
    ])
    try #require(result.status == 1, Comment(rawValue: result.error))
    #expect(result.output == "db-1  | service output\n")
    let events = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    let failure = try #require(events.last { $0["error"] == true }?["message"].string)
    #expect(failure.contains("container lifecycle-db-1 is unhealthy"))
    switch mode {
    case "silent":
      #expect(failure.hasSuffix("health check exited with status 23"))
    case "large":
      #expect(failure.contains("health check exited with status 42"))
      #expect(failure.hasSuffix("last line"))
      #expect(failure.contains("line 12"))
      #expect(!failure.contains("line 11"))
      #expect(!failure.contains("first line"))
    case "long-line":
      let diagnostic = try #require(failure.components(separatedBy: "status 27: ").last)
      #expect(diagnostic.utf8.count <= 2048)
      #expect(diagnostic.hasSuffix("end of report"))
      #expect(!diagnostic.contains("first byte"))
    default:
      #expect(failure.contains("health check exceeded timeout"))
      #expect(!failure.contains("exited with status"))
    }
    let log = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(log.status == 0 && log.output == "service output\n")
    try fixture.succeeds(["down"])
    if mode == "timeout" {
      let recorded = try String(
        contentsOf: fixture.directory.appendingPathComponent("probe-pids"), encoding: .utf8)
      let probes = recorded.split(whereSeparator: \.isNewline)
      try #require(!probes.isEmpty)
      for probe in probes {
        let pid = try #require(pid_t(probe))
        try #require(pid > 1)
        let status = kill(pid, 0)
        let error = errno
        #expect(status == -1 && error == ESRCH, "Timeout probe PID \(pid) is still alive")
      }
    }
  }

  @Test func managedLogsAndEventsKeepIndividualStarts() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          restart: on-failure:1
          logging: {driver: json-file, options: {max-size: "150", max-file: "4"}}
      """)
    try fixture.exitOnStart()
    try Data().write(to: fixture.directory.appendingPathComponent("partial-start"))
    let result = try fixture.invoke(["up", "--no-log-prefix", "db"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "first\nsecond\nfirst\nsecond\n")
    var previous = try fixture.record("lifecycle-db-1")
    previous["status"]["startedDate"] = "2026-01-01T01:00:01Z"
    try Value.array([previous]).json().write(
      to: fixture.directory.appendingPathComponent("next-inventory"), atomically: true,
      encoding: .utf8)
    let retained = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(retained.status == 0, Comment(rawValue: retained.error))
    #expect(retained.output == "first\nsecond\nfirst\nsecond\n")
    let tail = try fixture.invoke(["logs", "--no-log-prefix", "--tail", "2", "db"])
    #expect(tail.status == 0 && tail.output == "first\nsecond\n")
    let history = try fixture.invoke(["events", "--json", "--since", "10m", "--until", "-1s", "db"])
    let actions = try history.output.split(whereSeparator: \.isNewline).map {
      try Value.parseJSON(String($0))["action"]
    }
    #expect(actions == ["create", "start", "die", "start", "die"])
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [
    (["--no-attach", "other", "--no-attach", "absent"], false),
    (["--attach", "db", "--no-attach", "other", "--no-attach", "absent"], true),
    (["--attach", "db", "--no-attach", "db"], false),
  ])
  func upAppliesAttachmentOverrides(flags: [String], streams: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          attach: false
        other:
          image: alpine:other
          network_mode: none
      """)
    try Data("live output\n".utf8).write(
      to: fixture.directory.appendingPathComponent("logging-output"))

    let invalid = try fixture.invoke(["up", "--dry-run", "--attach", "other", "db"])
    #expect(invalid.status != 0)
    #expect(invalid.error.contains("service other was not selected for up"))

    let attached = try fixture.invoke(["up", "--no-log-prefix"] + flags + ["db"])
    #expect(attached.status == 0, Comment(rawValue: attached.error))
    #expect(attached.output == (streams ? "live output\n" : ""))
    let containers = try fixture.invoke(["ps", "--all", "--quiet"])
    #expect(containers.status == 0, Comment(rawValue: containers.error))
    #expect(containers.output == "lifecycle-db-1\n")
    try fixture.succeeds(["down"])
  }

  @Test(arguments: ["web", "absent"])
  func upWithoutStartIgnoresAttachmentSelection(_ service: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let up = ["up", "--no-build", "--pull=never"]
    let invalid = try fixture.invoke(up + ["--attach", service, "db"])
    #expect(
      invalid.status != 0 && invalid.error.contains("service \(service) was not selected for up"))

    let createOnly = up + ["--no-start"]
    let invalidExit = try fixture.invoke(createOnly + ["--exit-code-from", service, "db"])
    #expect(
      invalidExit.status != 0
        && invalidExit.error.contains("service \(service) was not selected for up"))
    let incompatible = try fixture.invoke(
      createOnly + ["--attach-dependencies", "--attach", service, "db"])
    #expect(
      incompatible.status != 0
        && incompatible.error.contains("cannot combine --attach and --attach-dependencies"))
    #expect(try fixture.takeActions().isEmpty)

    try fixture.succeeds(createOnly + ["--attach", service, "db"])
    #expect(try fixture.takeActions() == ["create lifecycle-db-1"])
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
  }

  @Test func loggingNoneStreamsForegroundWithoutHistory() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging: {driver: none}
      """)
    try Data("live output\n".utf8).write(
      to: fixture.directory.appendingPathComponent("logging-output"))
    try Data().write(to: fixture.directory.appendingPathComponent("logging-error"))
    let attached = try fixture.invoke(["up", "--no-log-prefix", "db"])
    #expect(attached.status == 0)
    #expect(attached.output == "live output\n")
    #expect(attached.error.contains("guest diagnostic\n"))
    let history = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(history.status == 0 && history.output.isEmpty)
    #expect(history.error.contains("configured logging driver does not support reading"))
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [
    ("json-file", "", false), ("json-file", ", compress: \"true\"", true),
    ("local", "", true), ("local", ", compress: \"false\"", false),
    ("json-file", ", mode: non-blocking, max-buffer-size: 8k, compress: \"true\"", true),
    ("local", ", mode: non-blocking", true),
  ])
  func managedLogRotationRetainsOnlyTheConfiguredFiles(
    driver: String, compress: String, compressed: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging: {driver: \(driver), options: {max-size: 1k, max-file: "2"\(compress)}}
      """)
    let content = (1...5).map { "line-\($0):" + String(repeating: "x", count: 500) + "\n" }
    try Data(content.joined().utf8).write(
      to: fixture.directory.appendingPathComponent("logging-output"))
    try fixture.succeeds(["up", "-d", "db"])
    try fixture.succeeds(["wait", "db"])
    let archive = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent == "output.jsonl.1" })
    #expect(try Data(contentsOf: archive).starts(with: [0x1f, 0x8b]) == compressed)
    let history = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(history.status == 0)
    #expect(history.output == content.suffix(3).joined())
    let tail = try fixture.invoke(["logs", "--tail", "1", "--timestamps", "--no-log-prefix", "db"])
    let stamp = try #require(tail.output.split(separator: " ", maxSplits: 1).first)
    #expect(tail.status == 0)
    #expect(stamp.wholeMatch(of: #/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{9}Z/#) != nil)
    #expect(tail.output.hasSuffix(" " + content[4]))
    let zero = try fixture.invoke(["logs", "--tail", "0", "--no-log-prefix", "db"])
    #expect(zero.status == 0 && zero.output.isEmpty)
    try fixture.succeeds(["down"])
  }

  @Test(arguments: ["json-file", "local"])
  func managedLogMetadataSelectsOnlyRequestedContainerFields(_ driver: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          labels: {owner: team, role: original, region.id: east, omit: ignored-label}
          logging:
            driver: \(driver)
            options:
              labels: owner,role,missing
              labels-regex: '^region[.]'
              env: role,UNSET
              env-regex: '^DISPLAY_'
              tag: '{{.Name}}/{{.ImageName}}'
      """)
    try fixture.succeeds(["create", "db"])
    let id = "lifecycle-db-1"
    var record = try fixture.record(id)
    record["configuration"]["initProcess"]["environment"] = [
      "role=worker", "DISPLAY_NAME=alpha=beta", "PRIVATE=ignored-variable",
    ]
    try record.json().write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"), atomically: true,
      encoding: .utf8)
    try Data("payload\n".utf8).write(to: fixture.directory.appendingPathComponent("logging-output"))
    try fixture.succeeds(["start", "db"])
    try fixture.succeeds(["wait", "db"])
    let output = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent == "output.jsonl" })
    let data = try String(contentsOf: output, encoding: .utf8)
    let first = try #require(data.split(separator: "\n").first)
    let attrs = try Value.parseJSON(String(first))["attrs"]
    #expect(
      attrs == [
        "owner": "team", "region.id": "east", "role": "worker", "DISPLAY_NAME": "alpha=beta",
        "tag": "lifecycle-db-1/alpine:db",
      ])
    #expect(!data.contains("ignored-variable") && !data.contains("ignored-label"))
    let logs = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(logs.output == "payload\n" && logs.error.isEmpty)
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [
    ("json-file", "max-size: -1", "must be at least 1"),
    ("local", "max-size: -1", "must be at least 0"),
    ("local", "env-regex: '['", "invalid regular expression"),
    ("json-file", "labels-regex: '('", "invalid regular expression"),
    ("json-file", "tag: '{{.Name'", "template"),
    ("json-file", "compress: \"true\"", "requires a positive max-size"),
    ("json-file", "compress: \"true\", max-size: 1k", "max-file of at least 2"),
    ("local", "compress: \"yes\"", "must be a boolean"),
    ("local", "max-file: 1", "requires a max-file of at least 2"),
    ("local", "mode: invalid", "must be blocking or non-blocking"),
    ("local", "mode: blocking, max-buffer-size: 1m", "requires mode=non-blocking"),
    ("json-file", "max-buffer-size: 1m", "requires mode=non-blocking"),
    ("json-file", "mode: non-blocking, max-buffer-size: -1", "must be a nonnegative byte size"),
    ("local", "mode: non-blocking, max-buffer-size: malformed", "must be a byte size"),
    ("none", "mode: non-blocking", "unsupported none logging option mode"),
    ("none", "compress: \"false\"", "unsupported none logging option compress"),
  ])
  func managedLogDriverRejectsUnsupportedOptions(
    driver: String, options: String, diagnostic: String
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging: {driver: \(driver), options: {\(options)}}
      """)
    let result = try fixture.invoke(["create", "db"])
    #expect(result.status == 1)
    #expect(result.error.contains(diagnostic), Comment(rawValue: result.error))
  }

  @Test func managedLogBufferDrainsTheGuestWhileRotationIsBlocked() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging:
            driver: json-file
            options: {mode: non-blocking, max-buffer-size: 64, max-size: 1, max-file: 16}
      """)
    try fixture.prepareLogGate()
    let ready = "attached\n"
    try Data(ready.utf8).write(to: fixture.directory.appendingPathComponent("attach-ready"))
    let seed = String(repeating: "oversized", count: 2_000) + "\nseed\n"
    try Data(seed.utf8).write(to: fixture.directory.appendingPathComponent("seed"))
    let payload = "first\nsecond\nthird\n" + String(repeating: "overflow\n", count: 131_072)
    try Data(payload.utf8).write(to: fixture.directory.appendingPathComponent("burst"))
    try fixture.succeeds(["up", "-d", "db"])
    defer { try? fixture.succeeds(["down"]) }
    let attachment = try fixture.launch(
      ["attach", "--no-stdin", "--sig-proxy=false", "db"], capture: "buffer-attach-")
    defer {
      if attachment.child.isRunning {
        kill(attachment.child.processIdentifier, SIGKILL)
        attachment.child.waitUntilExit()
      }
    }
    try fixture.awaitLiveOutput(ready, file: "buffer-attach-output")
    try fixture.releaseLogGate("seed")
    do {
      let follower = try fixture.launch(["logs", "--follow", "--no-log-prefix", "db"])
      defer {
        if follower.child.isRunning {
          kill(follower.child.processIdentifier, SIGKILL)
          follower.child.waitUntilExit()
        }
      }
      try #require(fixture.waitForOutput("seed\n"))
    }
    let lock = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent == "output.jsonl.lock" })
    do {
      let descriptor = open(lock.path, O_RDONLY | O_CLOEXEC)
      try #require(descriptor >= 0)
      defer { close(descriptor) }
      try #require(flock(descriptor, LOCK_SH) == 0)
      try fixture.releaseLogGate("burst")
      try fixture.releaseLogGate("finish")
      // Live attachment finishes after the guest pipes drain, even while rotation is blocked.
      let live = try fixture.result(attachment, timeout: .seconds(10))
      try #require(live.status == 0, Comment(rawValue: live.error))
      #expect(live.output.hasSuffix(payload))
    }
    try fixture.succeeds(["wait", "db"])
    let history = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    let lines = history.output.split(separator: "\n")
    #expect(history.status == 0, Comment(rawValue: history.error))
    let seedIndex = try #require(lines.firstIndex(of: "seed"))
    let retained = lines[seedIndex...]
    #expect(retained.starts(with: ["seed", "first", "second", "third"]))
    #expect(retained.dropFirst(4).allSatisfy { $0 == "overflow" })
    #expect(retained.count < 14)
  }

  @Test func localLogDriverCanRotateEveryRecord() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging: {driver: local, options: {max-size: 0, max-file: 2, mode: blocking}}
      """)
    try Data("first\nsecond\nthird\n".utf8).write(
      to: fixture.directory.appendingPathComponent("logging-output"))
    try fixture.succeeds(["up", "-d", "db"])
    try fixture.succeeds(["wait", "db"])
    let history = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(history.status == 0 && history.output == "second\nthird\n")
    try fixture.succeeds(["down"])
  }

  @Test func managedLogFollowDoesNotReplayCompressedArchives() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging: {driver: json-file, options: {max-size: 1, max-file: 6, compress: "true"}}
      """)
    try fixture.prepareLogGate(seed: "seed\n")
    try Data("out-1\nout-2\nout-3\n".utf8).write(
      to: fixture.directory.appendingPathComponent("out-1"))
    try Data("err-1\nerr-2\nerr-3\n".utf8).write(
      to: fixture.directory.appendingPathComponent("err-1"))
    try fixture.succeeds(["up", "-d", "db"])
    let follower = try fixture.launch(["logs", "--follow", "--tail", "1", "--no-log-prefix", "db"])
    defer {
      if follower.child.isRunning {
        kill(follower.child.processIdentifier, SIGKILL)
        follower.child.waitUntilExit()
      }
      try? fixture.succeeds(["down"])
    }
    try #require(fixture.waitForOutput("seed\n"))
    try fixture.releaseLogGate("out-1")
    try #require(fixture.waitForOutput("out-3\n"))
    try fixture.releaseLogGate("err-1")
    try #require(fixture.waitForOutput("err-3\n"))
    try fixture.releaseLogGate("finish")
    let followed = try fixture.result(follower)
    #expect(followed.status == 0, Comment(rawValue: followed.error))
    #expect(followed.output == "seed\nout-1\nout-2\nout-3\nerr-1\nerr-2\nerr-3\n")
    #expect(followed.error.isEmpty)
    let retained = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(retained.status == 0 && retained.output == "out-1\nout-2\nout-3\nerr-1\nerr-2\nerr-3\n")
    let tail = try fixture.invoke(["logs", "--no-log-prefix", "--tail", "4", "db"])
    #expect(tail.status == 0 && tail.output == "out-3\nerr-1\nerr-2\nerr-3\n")
  }

  @Test func loggingNoneReclaimsConsumedAttachmentBlocks() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          logging: {driver: none}
      """)
    let output =
      String(repeating: String(repeating: "x", count: 1023) + "\n", count: 1024)
      + "complete\n"
    try fixture.prepareLogGate()
    try Data(output.utf8).write(to: fixture.directory.appendingPathComponent("out-1"))
    try Data("diagnostic\n".utf8).write(to: fixture.directory.appendingPathComponent("err-1"))
    let attached = try fixture.launch(["up", "--no-log-prefix", "db"])
    defer {
      if attached.child.isRunning {
        kill(attached.child.processIdentifier, SIGKILL)
        attached.child.waitUntilExit()
      }
      try? fixture.succeeds(["down"])
    }
    try fixture.releaseLogGate("out-1")
    try #require(fixture.waitForOutput("complete\n"))
    let attachment = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent.hasPrefix("attachment-") })
    let poll = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + .seconds(5)
    var usage = stat()
    repeat {
      try #require(stat(attachment.path, &usage) == 0)
      if usage.st_blocks <= 32 { break }
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    } while DispatchTime.now() < deadline
    #expect(usage.st_size >= output.utf8.count)
    #expect(usage.st_blocks <= 32)
    try fixture.releaseLogGate("err-1")
    try #require(fixture.waitForOutput("diagnostic\n", file: "diagnostics"))
    try fixture.releaseLogGate("finish")
    let result = try fixture.result(attached)
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == output)
    #expect(result.error.contains("diagnostic\n"))
    let history = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(history.status == 0 && history.output.isEmpty)
    #expect(history.error.contains("configured logging driver does not support reading"))
  }

  @Test(arguments: [
    ["--abort-on-container-exit"], ["--abort-on-container-failure"], ["--exit-code-from", "db"],
  ])
  func foregroundStopsRetriesFromAnExistingSupervisor(_ flags: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: on-failure, max_attempts: 1, delay: 1m}
      """)
    try fixture.prepareLogGate(seed: "earlier\n")
    try Data("live\n".utf8).write(to: fixture.directory.appendingPathComponent("attach-ready"))
    try fixture.succeeds(["up", "-d", "db"])
    let attached = try fixture.launch(["up", "--no-log-prefix"] + flags + ["db"])
    defer {
      if attached.child.isRunning {
        kill(attached.child.processIdentifier, SIGKILL)
        attached.child.waitUntilExit()
      }
      try? fixture.succeeds(["down"])
    }
    try fixture.awaitLiveOutput("live\n", file: "output")
    try fixture.releaseLogGate("finish:37")
    let result = try fixture.result(attached)
    #expect(result.status == 37, Comment(rawValue: result.error))
    let lines = result.output.split(separator: "\n")
    #expect(lines.drop(while: { $0 == "live" }) == ["after"])
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    #expect(try fixture.invoke(["wait", "db"]).status == 37)
  }

  @Test func abortOnFailureLetsASuccessfulAttemptRestart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: any, max_attempts: 1, delay: 100ms}
      """)
    try fixture.prepareLogGate(seed: "earlier\n")
    try Data("live\n".utf8).write(to: fixture.directory.appendingPathComponent("attach-ready"))
    try fixture.succeeds(["up", "-d", "db"])
    let attached = try fixture.launch([
      "up", "--abort-on-container-failure", "--exit-code-from", "db", "--no-log-prefix", "db",
    ])
    defer {
      if attached.child.isRunning {
        kill(attached.child.processIdentifier, SIGKILL)
        attached.child.waitUntilExit()
      }
      try? fixture.succeeds(["down"])
    }
    try fixture.awaitLiveOutput("live\n", file: "output")
    try fixture.releaseLogGate("finish:0")
    try #require(fixture.waitForOutput("earlier\n"))
    try fixture.releaseLogGate("finish:37")
    let result = try fixture.result(attached)
    #expect(result.status == 37, Comment(rawValue: result.error))
    let lines = result.output.split(separator: "\n")
    #expect(lines.drop(while: { $0 == "live" }) == ["after", "earlier", "after"])
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-db-1", "start lifecycle-db-1", "start lifecycle-db-1",
      ])
  }

  @Test func explicitStopCancelsPendingRestartsAndRepeatedUpDoesNotDuplicateThem() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          restart: unless-stopped
          deploy:
            restart_policy: {condition: any, delay: 1m}
      """)
    try fixture.succeeds(["up", "-d"])
    try fixture.succeeds(["up", "-d"])
    try fixture.succeeds(["-p", "lifecycle", "stop", "db"])
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    try fixture.succeeds(["down"])
    #expect(try fixture.takeActions() == ["delete lifecycle-db-1"])
  }

  @Test(arguments: ["always", "unless-stopped", "on-failure"])
  func runtimeResetKeepsRestartPolicyAndRetryLimit(condition: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: \(condition), max_attempts: 1, delay: 10ms}
      """)
    try fixture.holdAttachedForRuntimeReset()
    try fixture.exitOnStart()
    try fixture.succeeds(["up", "-d"])
    try fixture.resetRuntime()

    let row = try fixture.waitForDatabaseExit()
    #expect(row["State"] == (condition == "on-failure" ? "created" : "exited"))
    #expect(row["ExitCode"] == (condition == "on-failure" ? 0 : 37))
    var expected = ["create lifecycle-db-1", "start lifecycle-db-1"]
    if condition != "on-failure" { expected.append("start lifecycle-db-1") }
    #expect(try fixture.takeActions() == expected)
    try fixture.succeeds(["down"])
  }

  @Test(arguments: [false, true])
  func statusRefreshesAnInventoryReadThatOverlapsTheFinalRestart(reset: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, restart: 'on-failure:1'}}")
    try fixture.exitOnStart()
    try fixture.succeeds(["up", "--no-log-prefix", "db"])
    var earlier = try fixture.record("lifecycle-db-1")
    earlier["status"] =
      reset
      ? ["state": "stopped"]
      : ["state": "stopped", "startedDate": "2026-01-01T01:00:01Z"]
    func replayPreviousInventory() throws {
      try Value.array([earlier]).json().write(
        to: fixture.directory.appendingPathComponent("next-inventory"), atomically: true,
        encoding: .utf8)
    }
    try replayPreviousInventory()
    let ps = try fixture.invoke(["ps", "-a", "--format", "json", "db"])
    let row = try Value.parseJSON(ps.output)
    #expect(row["State"] == "exited")
    #expect(row["ExitCode"] == 37)
    try replayPreviousInventory()
    let wait = try fixture.invoke(["wait", "db"])
    #expect(wait.status == 37)
    #expect(wait.output.contains("exited with status code 37"))
    try fixture.succeeds(["down"])
  }

  @Test func recoverySkipsAReplacementWithTheSameName() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, restart: 'always'}}")
    try fixture.holdAttachedForRuntimeReset()
    try fixture.succeeds(["up", "-d"])
    try fixture.resetRuntime(replacing: true)

    let row = try fixture.waitForDatabaseExit()
    #expect(row["State"] == "created")
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    try fixture.succeeds(["down"])
  }

  @Test func explicitStopCancelsRecoveryAfterRuntimeReset() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: unless-stopped, delay: 1m}
      """)
    try fixture.holdAttachedForRuntimeReset()
    try fixture.succeeds(["up", "-d"])
    try fixture.resetRuntime()
    try fixture.succeeds(["-p", "lifecycle", "stop", "db"])

    let row = try fixture.waitForDatabaseExit()
    #expect(row["State"] == "created")
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    try fixture.succeeds(["down"])
  }

  @Test func deployPolicyOverridesRestartForADetachedService() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          restart: always
          deploy:
            restart_policy: {condition: on-failure, max_attempts: 1, delay: 5ms}
      """)
    try fixture.succeeds(["up", "-d", "db"])
    let result = try fixture.invoke(["wait", "db"])
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-db-1", "start lifecycle-db-1", "start lifecycle-db-1",
      ])
    try fixture.succeeds(["down"])
  }

  @Test func foregroundExitCodeFromStopsAfterTheFirstSupervisedAttempt() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: on-failure, max_attempts: 2, delay: 1m}
      """)
    let result = try fixture.invoke(["up", "--exit-code-from", "db", "--no-log-prefix", "db"])
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(result.output == "first\nsecond\n")
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    try fixture.succeeds(["down"])
  }

  @Test func restartPoliciesAreCheckedBeforeMutationAndNeverApplyToRun() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    for policy in ["always:3", "on-failure:-1", "on-failure:six", "sometimes"] {
      try fixture.writeProject(
        "services: {db: {image: 'alpine:db', network_mode: none, restart: '\(policy)'}}")
      let result = try fixture.invoke(["up", "-d"])
      #expect(result.status == 1)
      #expect(result.error.contains("restart"))
      #expect(try fixture.takeActions().isEmpty)
    }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, restart: 'always'}}")
    #expect(try fixture.invoke(["run", "--name", "once", "-T", "db", "true"]).status == 37)
    #expect(try fixture.takeActions() == ["run once true"])
  }

  @Test func waitRecoversAnAttachedExitOnlyForTheSameContainerStart() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    let attached = try fixture.invoke(["up", "--exit-code-from", "db", "db"])
    try #require(attached.status == 37, Comment(rawValue: attached.error))
    #expect(try fixture.invoke(["-p", "lifecycle", "wait", "db"]).status == 37)
    let record = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json")
    var entry = try Value.parseJSON(String(contentsOf: record, encoding: .utf8))
    entry["status"]["startedDate"] = "2026-01-02T01:00:00Z"
    try entry.json().write(to: record, atomically: true, encoding: .utf8)
    let later = try fixture.invoke(["wait", "db"])
    #expect(later.status == 0)
    #expect(later.error.contains("exit code"))
  }

  @Test(arguments: [false, true])
  func waitObservesRetainedOneOffExitAfterInventoryStops(_ healthDisabled: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareOneOffHealth(
      image: ["CMD", "one-off-probe"], healthcheck: healthDisabled ? "{disable: true}" : "{}")
    let id = "delayed-attachment"
    let attached = try fixture.launch(["run", "-T", "--name", id, "db"], capture: "attached-")
    var waiter: LifecycleFixture.Invocation?
    defer {
      if attached.child.isRunning {
        try? fixture.releaseDetachedRun(id, code: 29)
        _ = try? fixture.result(attached, timeout: .seconds(5))
      }
      if let waiter, waiter.child.isRunning {
        _ = try? fixture.result(waiter, timeout: .seconds(5))
      }
    }
    let recordPath = "records/\(id).json"
    try #require(
      fixture.waitForOutput(#""state":"running""#, file: recordPath, timeout: .seconds(5)))
    var record = try fixture.record(id)
    record["status"]["state"] = "stopped"
    try record.json().write(
      to: fixture.directory.appendingPathComponent(recordPath), atomically: true, encoding: .utf8)

    let waiting = try fixture.launch(
      ["wait", "db"], environment: ["COMPOSE_TEST_ATTACHED_WAIT": "1"])
    waiter = waiting
    try #require(
      fixture.waitForOutput(
        "inventory\ninventory\n", file: "attached-wait-inventory", timeout: .seconds(4)),
      "wait did not keep observing the stopped one-off while the attachment was still active")
    try #require(waiting.child.isRunning)
    try fixture.releaseDetachedRun(id, code: 29)

    let run = try fixture.result(attached, timeout: .seconds(5))
    #expect(run.status == 29, Comment(rawValue: run.error))
    let waited = try fixture.result(waiting, timeout: .seconds(5))
    #expect(waited.status == 29, Comment(rawValue: waited.error))
    #expect(waited.output.contains("container \"\(id)\" exited with status code 29"))
  }

  @Test(arguments: ["run", "up", "supervised"])
  func attachedExitSurvivesRuntimeCleanup(mode: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try Data().write(to: fixture.directory.appendingPathComponent("attached-finish-later"))
    if mode == "supervised" {
      try fixture.writeProject(
        """
        services:
          db:
            image: alpine:db
            network_mode: none
            deploy:
              restart_policy: {condition: on-failure, max_attempts: 1, delay: 1m}
        """)
    }
    let arguments =
      mode == "run"
      ? ["run", "-T", "--name", "once", "db"] : ["up", "--exit-code-from", "db", "db"]
    let result = try fixture.invoke(arguments)
    #expect(result.status == 37, Comment(rawValue: result.error))
    if mode == "supervised" {
      #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    }
    let inventory = try fixture.invoke(["ps", "-a", "--format", "json", "db"])
    try #require(inventory.status == 0, Comment(rawValue: inventory.error))
    let row = try Value.parseJSON(inventory.output)
    #expect(row["State"] == "exited")
    #expect(row["ExitCode"] == 37)
  }

  @Test(arguments: ["restart", "inventory-error"])
  func oneOffExitStatusIsScopedToItsStart(outcome: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try outcome.write(
      to: fixture.directory.appendingPathComponent("attached-finish-later"),
      atomically: true, encoding: .utf8)
    let result = try fixture.invoke(["run", "-T", "--name", "once", "db"])
    #expect(result.status == 37, Comment(rawValue: result.error))
    let inventory = try fixture.invoke(["ps", "-a", "--format", "json", "db"])
    try #require(inventory.status == 0, Comment(rawValue: inventory.error))
    let row = try Value.parseJSON(inventory.output)
    #expect(row["State"] == "exited")
    #expect(row["ExitCode"].isNull)
  }

  @Test func activeAttemptFinishesRecordingAfterRestartSupervisorDies() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, restart: 'on-failure:2'}}")
    try fixture.prepareLogGate(seed: "before\n")
    try fixture.succeeds(["up", "-d", "db"])

    try fixture.terminateSupervisionProcess("__supervise")

    try fixture.releaseLogGate("finish:43")
    let waited = try fixture.invoke(["wait", "db"])
    #expect(waited.status == 43, Comment(rawValue: waited.error))
    #expect(waited.output.contains("exited with status code 43"))

    let result = try fixture.invoke(["ps", "-a", "--format", "json", "db"])
    let row = try Value.parseJSON(result.output)
    #expect(row["State"] == "exited")
    #expect(row["ExitCode"] == 43)
    let logs = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(logs.output == "before\nafter\n")
    try fixture.succeeds(["down"])
    let history = try fixture.invoke(["events", "--json", "--since", "5m", "--until=-1s", "db"])
    let events = try history.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(events.map { $0["action"].string } == ["create", "start", "die", "destroy"])
    #expect(events.first { $0["action"] == "die" }?["attributes"]["exitCode"] == "43")
  }

  @Test func retryContinuesWhenDetachedUpExitsBeforeReadiness() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, restart: 'on-failure:1'}}")
    try fixture.exitOnStart()
    let gate = fixture.directory.appendingPathComponent("start-release")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let fd = open(gate.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    let release = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let permitStart = Data("start\n".utf8)
    let up = try fixture.launch(["up", "-d", "db"])
    defer {
      if up.child.isRunning {
        kill(up.child.processIdentifier, SIGKILL)
        up.child.waitUntilExit()
      }
      try? release.write(contentsOf: permitStart)
      try? fixture.succeeds(["down"])
    }
    try #require(fixture.waitForOutput("start lifecycle-db-1\n", file: "actions"))
    try #require(kill(up.child.processIdentifier, SIGKILL) == 0)
    up.child.waitUntilExit()
    try fixture.succeeds(["start", "db"])
    try release.write(contentsOf: permitStart)

    let waited = try fixture.invoke(["wait", "db"])
    #expect(waited.status == 37, Comment(rawValue: waited.error))
    #expect(waited.output.contains("exited with status code 37"))
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-db-1", "start lifecycle-db-1", "start lifecycle-db-1",
      ])
    let logs = try fixture.invoke(["logs", "--no-log-prefix", "db"])
    #expect(logs.output == "first\nsecond\nfirst\nsecond\n")
    try fixture.succeeds(["down"])
  }

  @Test func alwaysRestartsAndContinuesFollowingAfterTheObserverDies() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          deploy:
            restart_policy: {condition: any, max_attempts: 1, delay: 100ms}
      """)
    try fixture.exitOnStart()
    try Data().write(to: fixture.directory.appendingPathComponent("hold-first-start"))
    try fixture.succeeds(["up", "-d", "db"])
    defer { try? fixture.succeeds(["down"]) }
    let follower = try fixture.launch(["logs", "--follow", "--timestamps", "--no-log-prefix", "db"])
    defer {
      if follower.child.isRunning {
        kill(follower.child.processIdentifier, SIGKILL)
        follower.child.waitUntilExit()
      }
    }
    try #require(fixture.waitForOutput(" second\n"))
    try fixture.terminateSupervisionProcess("__observe_start")
    let fifo = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json.release")
    let descriptor = open(fifo.path, O_WRONLY | O_NONBLOCK)
    try #require(descriptor >= 0)
    let release = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try release.write(contentsOf: Data("43\n".utf8))
    try release.close()

    let result = try fixture.result(follower)
    #expect(result.status == 0, Comment(rawValue: result.error))
    let lines = result.output.split(separator: "\n")
    #expect(lines.map { $0.split(separator: " ").last } == ["first", "second", "first", "second"])
    #expect(
      lines.allSatisfy {
        $0.split(separator: " ").first.flatMap { containerDate(String($0)) } != nil
      })
    #expect(try fixture.invoke(["wait", "db"]).status == 37)
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-db-1", "start lifecycle-db-1", "start lifecycle-db-1",
      ])
  }

  @Test(arguments: [true, false])
  func completionTimeoutReleasesTheUnsupervisedAttachment(_ required: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_completed_successfully, required: \(required)}}
      """)
    try fixture.succeeds(["create", "db"])
    let settings = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent == "service.json" })
    try FileManager.default.removeItem(at: settings)
    try fixture.succeeds(["up", "-d", "--no-deps", "web"])
    try fixture.prepareLogGate()
    let run = try fixture.launch(["start", "--wait-timeout", "1", "web"])
    let result = try fixture.result(run, timeout: .seconds(7))
    #expect(result.status == (required ? 1 : 0), Comment(rawValue: result.error))
    #expect(
      result.error.contains(required ? "timeout waiting for dependencies" : "before the timeout"))
    let launcher = try String(
      contentsOf: fixture.directory.appendingPathComponent("logging-pid"), encoding: .utf8)
    let pid = try #require(pid_t(launcher))
    try #require(pid > 1)
    #expect(kill(pid, 0) == -1 && errno == ESRCH, "Attached worker PID \(pid) survived timeout")
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "running")
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "running")
  }

  @Test func failedStartBookkeepingReleasesTheAttachedWorker() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create", "db"])
    try fixture.prepareLogGate()
    let settings = try #require(
      fixture.managedOutputFiles().first { $0.lastPathComponent == "service.json" })
    let observation = settings.deletingLastPathComponent().appendingPathComponent("observed.json")
    try FileManager.default.createDirectory(at: observation, withIntermediateDirectories: false)

    let result = try fixture.invoke(["start", "db"])
    #expect(result.status != 0, Comment(rawValue: result.error))
    let launcher = try String(
      contentsOf: fixture.directory.appendingPathComponent("logging-pid"), encoding: .utf8)
    let pid = try #require(pid_t(launcher))
    try #require(pid > 1)
    let status = kill(pid, 0)
    let error = errno
    #expect(status == -1 && error == ESRCH, "Attached worker PID \(pid) survived failed startup")
  }

  @Test func supervisedLaunchFailurePreservesTheClientStatus() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, restart: 'on-failure:1'}}")
    try Data().write(to: fixture.directory.appendingPathComponent("reject-start"))
    let result = try fixture.invoke(["up", "--exit-code-from", "db", "db"])
    #expect(result.status == 29, Comment(rawValue: result.error))
    #expect(result.error.contains("guest could not start"))
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
  }

  @available(macOS 26, *)
  @Test func initNetworkModeTakesPrecedenceOverInheritedAttachments() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared", "back"])
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          pre_start:
            - {command: [prepare], network_mode: none}
            - {command: [finish], networks: [back]}
      networks:
        default: {name: shared, external: true}
        back: {external: true}
      """)
    try fixture.succeeds(["up", "-d"])
    let networks = try String(
      contentsOf: fixture.directory.appendingPathComponent("init-networks"), encoding: .utf8)
    let steps = networks.split(separator: "\n").map {
      Set($0.split(separator: " ").map(String.init))
    }
    #expect(steps == [["none"], ["shared", "back"]])
  }

  @Test func sharedInitOmitsTheScaledParentsTmpfs() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          tmpfs: [/private]
          pre_start:
            - {command: [shared], tmpfs: [/scratch]}
            - {command: [each], per_replica: true}
      """)
    try fixture.succeeds(["up", "-d", "--scale", "app=2"])
    let temporaryMounts = try String(
      contentsOf: fixture.directory.appendingPathComponent("init-tmpfs"), encoding: .utf8)
    #expect(
      temporaryMounts.split(whereSeparator: \.isNewline) == [" /scratch", " /private", " /private"])
  }

  @Test(arguments: [false, true])
  func initUsesTheLastFileAtEachInheritedTarget(_ aliases: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          configs: [settings]
          secrets: [token]
          pre_start:
            - command: [read-mounted-files]
              configs: [{source: initial, target: \(aliases ? "/unused/../settings" : "/settings")}]
              secrets: [{source: temporary, target: \(aliases ? "./token" : "token")}]
      configs:
        settings: {file: ./settings}
        initial: {file: ./initial}
      secrets:
        token: {file: ./token}
        temporary: {file: ./temporary}
      """)
    for file in ["settings", "initial", "token", "temporary"] {
      try Data((file + "\n").utf8).write(to: fixture.directory.appendingPathComponent(file))
    }
    try fixture.succeeds(["up", "-d"])
    let contents = try String(
      contentsOf: fixture.directory.appendingPathComponent("init-output"), encoding: .utf8)
    #expect(contents.split(separator: "\n").sorted() == ["initial", "temporary"])
    #expect(try fixture.takeActions().last == "start lifecycle-app-1")
  }

  @Test func initKeepsTheParentsEffectiveMountAtACollidingTarget() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          volumes: [./shared:/settings:ro]
          configs: [settings]
          pre_start: [{command: [read-mounted-files]}]
      configs:
        settings: {file: ./settings}
      """)
    for file in ["settings", "shared"] {
      try Data(file.utf8).write(to: fixture.directory.appendingPathComponent(file))
    }
    try fixture.succeeds(["up", "-d"])
    let contents = try String(
      contentsOf: fixture.directory.appendingPathComponent("init-output"), encoding: .utf8)
    #expect(contents == "shared")
    #expect(try fixture.takeActions().last == "start lifecycle-app-1")
  }

  @Test(arguments: [false, true])
  func initKeepsStagedFilesUntilAppleRemovesTheRunner(_ replacesInheritedBind: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let inheritedVolume = replacesInheritedBind ? "volumes: [./parent:/settings:ro]" : ""
    let configMount =
      replacesInheritedBind
      ? "{source: settings, target: /unused/../settings, mode: '0444'}" : "settings"
    let source = replacesInheritedBind ? "file: ./settings" : "content: initial-value"
    if replacesInheritedBind {
      try Data("parent-value".utf8).write(to: fixture.directory.appendingPathComponent("parent"))
      try Data("initial-value".utf8).write(to: fixture.directory.appendingPathComponent("settings"))
    }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          \(inheritedVolume)
          pre_start:
            - command: [consume-config]
              configs: [\(configMount)]
      configs:
        settings: {\(source)}
      """)
    try fixture.succeeds(["up", "-d"])
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-app-1", "init alpine:web consume-config", "init config available",
        "start lifecycle-app-1",
      ])
    let path = try String(
      contentsOf: fixture.directory.appendingPathComponent("init-config"), encoding: .utf8)
    #expect(!FileManager.default.fileExists(atPath: path))
    if replacesInheritedBind {
      let parent = try String(
        contentsOf: fixture.directory.appendingPathComponent("mounts-lifecycle-app-1"),
        encoding: .utf8
      ).trimmingCharacters(in: .newlines)
      #expect(try String(contentsOfFile: parent, encoding: .utf8) == "parent-value")
    }
  }

  @Test(arguments: [(false, false), (true, false), (false, true)])
  func attachedHookDeliversBufferedOutputToASlowReader(_ json: Bool, _ nonblocking: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          post_start: [{command: [slow-output-hook]}]
      """)
    let gateURL = fixture.directory.appendingPathComponent("slow-output-gate")
    try #require(mkfifo(gateURL.path, 0o600) == 0)
    let gate = open(gateURL.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(gate >= 0)
    defer { close(gate) }
    try #"""
    use strict;
    use warnings;
    alarm 20;
    open my $actions, '>>', 'actions' or die $!;
    print $actions "slow-output-hook $$\n" or die $!;
    close $actions or die $!;
    open my $gate, '<', 'slow-output-gate' or die $!;
    exit 125 unless (<$gate> // '') eq "write\n";
    close $gate or die $!;

    syswrite(STDOUT, "h" x 512) == 512 or die "hook prefix: $!";
    while (1) {
      my $pending = -s STDOUT;
      defined $pending or die "hook pipe size: $!";
      last unless $pending;
      select undef, undef, undef, .01;
    }
    my $payload = ("abc\0def\r\n" x 4096);
    syswrite(STDOUT, $payload) == length($payload) or die "hook stdout: $!";
    my $error = ("stderr-only\n" x 512);
    syswrite(STDERR, $error) == length($error) or die "hook stderr: $!";
    exit 42;
    """#.write(
      to: fixture.directory.appendingPathComponent("slow-output-hook.pl"),
      atomically: true, encoding: .utf8)

    let pipe = Pipe()
    let reader = pipe.fileHandleForReading
    let writer = pipe.fileHandleForWriting
    defer {
      try? reader.close()
      try? writer.close()
    }
    let fd = writer.fileDescriptor
    let initial = fcntl(fd, F_GETFL)
    try #require(initial >= 0 && initial & O_NONBLOCK == 0)
    try #require(fcntl(fd, F_SETFL, initial | O_NONBLOCK) == 0)
    let filler = Data(repeating: 0x7e, count: 128 * 1024)
    let filled = filler.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    try #require(filled > 1024)
    var probe: UInt8 = 0x7e
    try #require(Darwin.write(fd, &probe, 1) == -1 && errno == EAGAIN)
    if !nonblocking { try #require(fcntl(fd, F_SETFL, initial) == 0) }
    let callerFlags = fcntl(fd, F_GETFL)
    let callerNoSIGPIPE = fcntl(fd, F_GETNOSIGPIPE)
    try #require(callerFlags >= 0 && (callerFlags & O_NONBLOCK != 0) == nonblocking)
    try #require(callerNoSIGPIPE == 0)

    let invocation = try fixture.launch(
      ["--progress", json ? "json" : "quiet", "up", "--no-attach", "db", "db"],
      environment: ["TMPDIR": fixture.directory.path], terminalOutput: writer)
    defer {
      if invocation.child.isRunning {
        kill(invocation.child.processIdentifier, SIGKILL)
        invocation.child.waitUntilExit()
      }
    }
    let actions = try fixture.waitForAction(prefix: "slow-output-hook ")
    let line = try #require(actions.first { $0.hasPrefix("slow-output-hook ") })
    let runner = try #require(line.split(separator: " ").last.flatMap { pid_t($0) })
    try #require(runner > 1)
    let processInfoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
    var owner = proc_bsdinfo()
    try #require(
      proc_pidinfo(runner, PROC_PIDTBSDINFO, 0, &owner, processInfoSize) == processInfoSize)
    try #require(owner.pbi_ppid == UInt32(invocation.child.processIdentifier))
    defer {
      var current = proc_bsdinfo()
      if proc_pidinfo(runner, PROC_PIDTBSDINFO, 0, &current, processInfoSize) == processInfoSize,
        current.pbi_status != UInt32(SZOMB), current.pbi_ppid == owner.pbi_ppid,
        current.pbi_start_tvsec == owner.pbi_start_tvsec,
        current.pbi_start_tvusec == owner.pbi_start_tvusec
      {
        kill(runner, SIGKILL)
      }
    }
    let queue = kqueue()
    try #require(queue >= 0)
    defer { close(queue) }
    var event = kevent64_s()
    event.ident = UInt64(runner)
    event.filter = Int16(EVFILT_PROC)
    event.flags = UInt16(EV_ADD | EV_ONESHOT)
    event.fflags = UInt32(NOTE_EXIT)
    try #require(kevent64(queue, &event, 1, nil, 0, 0, nil) == 0)
    let release = Data("write\n".utf8)
    let released = release.withUnsafeBytes { Darwin.write(gate, $0.baseAddress, $0.count) }
    try #require(released == release.count)
    var timeout = timespec(tv_sec: 5, tv_nsec: 0)
    try #require(kevent64(queue, nil, 0, &event, 1, 0, &timeout) == 1)
    try #require(event.ident == UInt64(runner) && event.fflags & UInt32(NOTE_EXIT) != 0)

    let poll = DispatchSemaphore(value: 0)
    func waitFor(_ phase: String, _ condition: () throws -> Bool) throws {
      let deadline = DispatchTime.now() + .seconds(5)
      while try !condition() {
        try #require(DispatchTime.now() < deadline, Comment(rawValue: phase))
        _ = poll.wait(timeout: .now() + .milliseconds(10))
      }
    }
    func bufferedBytes() throws -> Int {
      var info = stat()
      try #require(fstat(reader.fileDescriptor, &info) == 0)
      return Int(info.st_size)
    }
    let space = min(8192, filled)
    let first = try #require(try reader.read(upToCount: space))
    try #require(first == filler.prefix(space))
    try waitFor("waiting for buffered output after the prefix") {
      try bufferedBytes() > filled - space + 512
    }
    try #require(invocation.finished.wait(timeout: .now() + .milliseconds(250)) == .timedOut)
    #expect(fcntl(fd, F_GETFL) == callerFlags)
    #expect(fcntl(fd, F_GETNOSIGPIPE) == callerNoSIGPIPE)

    let error = Data(String(repeating: "stderr-only\n", count: 512).utf8)
    let expectedOutput =
      filler.prefix(filled) + Data(repeating: 0x68, count: 512)
      + Data(String(repeating: "abc\0def\r\n", count: 4096).utf8)
    let expectedCount = expectedOutput.count + (json ? error.count : 0)
    var received = first
    try waitFor("draining attached output") {
      let finished = !invocation.child.isRunning
      let available = try bufferedBytes()
      if available > 0 {
        try #require(received.count + available <= expectedCount)
        received.append(try #require(try reader.read(upToCount: available)))
        return false
      }
      return finished
    }
    let result = try fixture.result(invocation, timeout: .seconds(5))
    let diagnostics = try Data(contentsOf: invocation.diagnostics)
    #expect(result.status == 42, Comment(rawValue: String(result.error.suffix(500))))
    if json {
      let errorRange = try #require(received.range(of: error))
      received.removeSubrange(errorRange)
      #expect(!result.error.contains("stderr-only"))
      for line in result.error.split(separator: "\n") { _ = try Value.parseJSON(String(line)) }
    } else {
      #expect(diagnostics.starts(with: error))
    }
    #expect(received == expectedOutput)
    #expect(
      String(decoding: diagnostics.dropFirst(json ? 0 : error.count), as: UTF8.self)
        .contains("services.db.post_start[0] for container lifecycle-db-1 exited with status 42"))
    #expect(fcntl(fd, F_GETFL) == callerFlags)
    #expect(fcntl(fd, F_GETNOSIGPIPE) == callerNoSIGPIPE)
  }

  @Test(arguments: [
    ("stderr", false, false), ("stdout", false, false), ("stderr", true, false),
    ("stderr", true, true), ("stderr", false, true),
  ])
  func initFailureReportsBoundedOutputWithoutReadingInput(
    _ stream: String, _ json: Bool, _ attached: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          pre_start:
            - command: [diagnose, \(stream)]
              image: alpine:db
      """)
    let input = fixture.directory.appendingPathComponent("caller-input")
    try Data("reserved for the caller\n".utf8).write(to: input)
    let reader = try FileHandle(forReadingFrom: input)
    defer { try? reader.close() }
    let args = (json ? ["--progress=json"] : []) + ["up"] + (attached ? [] : ["-d"])
    let failed = try fixture.result(fixture.launch(args, input: reader))
    #expect(failed.status == 28, Comment(rawValue: failed.error))
    #expect(try reader.offset() == 0)
    #expect(
      try fixture.takeActions() == ["create lifecycle-app-1", "init alpine:db diagnose \(stream)"])
    if json {
      let events = try failed.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
      let event = try #require(events.last)
      #expect(event["error"] == true)
      #expect(event["message"].string?.contains("pre_start[0]") == true)
      #expect(!failed.error.contains("hook diagnostic"))
      #expect(failed.output.contains("hook diagnostic") == attached)
    } else {
      #expect(failed.error.contains("services.app.pre_start[0] launcher exited with status 28"))
      #expect(failed.error.contains("cc-init-"))
      #expect(failed.error.contains("alpine:db"))
      #expect(failed.error.contains("hook diagnostic on \(stream)"))
      if !attached {
        #expect(failed.output.isEmpty)
        #expect(!failed.error.contains("old hook output"))
        #expect(!failed.error.contains("discarded progress"))
        #expect(!failed.error.contains("stdout noise"))
        #expect(failed.error.utf8.count < 4096)
      }
    }
  }

  @Test func initContainersGateStartupAndRetryFromTheFailedStep() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          pre_start:
            - command: [prepare]
            - command: [retry]
              image: alpine:db
            - command: [finish]
      """)
    try fixture.succeeds(["create"])
    #expect(try fixture.takeActions() == ["create lifecycle-app-1"])
    let failed = try fixture.invoke(["start"])
    #expect(failed.status == 28)
    #expect(failed.error.contains("services.app.pre_start[1]"))
    #expect(try fixture.takeActions() == ["init alpine:web prepare", "init alpine:db retry"])
    let preview = try fixture.invoke(["--progress", "plain", "--dry-run", "up", "-d"])
    #expect(preview.status == 0)
    #expect(!preview.error.contains("app.pre_start[0]"))
    #expect(preview.error.contains("app.pre_start[1] x 1"))
    #expect(preview.error.contains("app.pre_start[2] x 1"))
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d"])
    #expect(
      try fixture.takeActions() == [
        "init alpine:db retry", "init alpine:web finish", "start lifecycle-app-1",
      ])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d", "--force-recreate"])
    #expect(
      try fixture.takeActions() == [
        "stop lifecycle-app-1", "delete lifecycle-app-1", "create lifecycle-app-1",
        "init alpine:web prepare", "init alpine:db retry", "init alpine:web finish",
        "start lifecycle-app-1",
      ])
  }

  @Test func dryRunShowsInitOnlyForReplicasThatStillNeedIt() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          pre_start:
            - command: [prepare]
            - command: [finish]
              per_replica: true
      """)
    let preview = ["--progress", "plain", "--dry-run"]
    let first = try fixture.invoke(preview + ["up", "-d"])
    #expect(first.status == 0)
    #expect(first.error.contains("app.pre_start[0] x 1"))
    #expect(first.error.contains("app.pre_start[1] x 1"))

    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    let restart = try fixture.invoke(preview + ["restart", "app"])
    #expect(restart.status == 0)
    #expect(!restart.error.contains("app.pre_start["))

    let scale = try fixture.invoke(preview + ["up", "-d", "--scale", "app=2"])
    #expect(scale.status == 0)
    #expect(!scale.error.contains("app.pre_start[0]"))
    #expect(scale.error.contains("app.pre_start[1] x 1"))

    let recreate = try fixture.invoke(preview + ["up", "-d", "--force-recreate"])
    #expect(recreate.status == 0)
    #expect(recreate.error.contains("app.pre_start[0] x 1"))
    #expect(recreate.error.contains("app.pre_start[1] x 1"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: ["1", "3"])
  func preparesSharedInitImagesBeforeCreationAndOnlyOncePerCommand(limit: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          pull_policy: always
          pre_start:
            - {image: 'alpine:db', command: [shared]}
            - {image: 'alpine:db', command: [each], per_replica: true}
        peer:
          image: alpine:db
          network_mode: none
          pull_policy: always
      """)
    let prefix = ["--parallel", limit]
    try fixture.succeeds(prefix + ["create", "--scale", "app=2", "app"])
    let created = try fixture.takeActions()
    #expect(created.prefix(2).sorted() == ["pull alpine:db", "pull alpine:web"])
    #expect(created.filter { $0.hasPrefix("pull ") }.count == 2)
    try fixture.succeeds(prefix + ["start", "app"])
    let started = try fixture.takeActions()
    #expect(!started.contains { $0.hasPrefix("pull ") })
    #expect(
      started.filter { $0.hasPrefix("init ") } == [
        "init alpine:db shared", "init alpine:db each", "init alpine:db each",
      ])
    try fixture.succeeds(prefix + ["up", "-d", "--force-recreate", "--scale", "app=2"])
    let recreated = try fixture.takeActions()
    #expect(
      recreated.filter { $0.hasPrefix("pull ") }.sorted() == ["pull alpine:db", "pull alpine:web"])
    #expect(recreated.filter { $0 == "init alpine:db each" }.count == 2)
  }

  @Test func initStepsRespectSharedAndPerReplicaScope() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          pre_start:
            - command: [prepare]
            - command: [finish]
              per_replica: true
      """)
    try fixture.succeeds(["up", "-d", "--scale", "app=2"])
    #expect(
      try fixture.takeActions().filter { $0.hasPrefix("init ") } == [
        "init alpine:web prepare", "init alpine:web finish", "init alpine:web finish",
      ])
    try fixture.succeeds(["scale", "app=3"])
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-app-3", "init alpine:web finish", "start lifecycle-app-3",
      ])
  }

  @Test func initCanReferenceAServiceCreatedByTheSameUp() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          depends_on: [store]
          pre_start:
            - command: [prepare]
              volumes_from: [store:ro]
        store:
          image: alpine:db
          network_mode: none
      """)
    let isolated = try fixture.invoke(["up", "-d", "--no-deps", "app"])
    #expect(isolated.status != 0)
    #expect(isolated.error.contains("volumes_from source 'store:ro' has no matching container"))
    #expect(try fixture.takeActions().isEmpty)

    try fixture.succeeds(["up", "-d", "app"])
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-store-1", "create lifecycle-app-1", "start lifecycle-store-1",
        "init alpine:web prepare", "start lifecycle-app-1",
      ])
  }

  @Test func invalidInitStepDoesNotCreateService() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          pre_start:
            - command: [prepare]
              privileged: true
      """)
    let result = try fixture.invoke(["up", "-d"])
    #expect(result.status == 1)
    #expect(result.error.contains("services.app.pre_start[0]"))
    #expect(result.error.contains("privileged"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func onlyReadOnlyDisksMayBeSharedByRunningServices() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    func writeProject(access: String) throws {
      try fixture.writeProject(
        """
        services:
          writer:
            image: alpine:web
            network_mode: none
            volumes: ["disk:/srv:\(access)"]
          reader:
            image: alpine:db
            network_mode: none
            volumes: ["disk:/data:ro"]
        volumes:
          disk: {}
        """)
    }
    try writeProject(access: "rw")
    let result = try fixture.invoke(["up", "-d"])
    #expect(result.status == 1)
    #expect(result.error.contains("lifecycle_disk"))
    #expect(result.error.contains("write access"))
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["--dry-run", "up", "-d", "writer"])
    try writeProject(access: "ro")
    try fixture.succeeds(["--dry-run", "up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func refusesToStartASecondWriterOnAnOccupiedDisk() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: none
          volumes: ["cache:/cache"]
      volumes:
        cache: { external: true, name: existing }
      """)
    try """
    {"id":"other-db","configuration":{"mounts":[{"type":{"volume":{"name":"existing"}},"options":[]}]},"status":{"state":"running"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/other-db.json"), atomically: true,
      encoding: .utf8)
    for invocation in [["up", "-d"], ["run", "-T", "--rm", "web", "true"]] {
      let result = try fixture.invoke(invocation)
      #expect(result.status == 1)
      #expect(result.error.contains("other-db"))
      #expect(try fixture.takeActions().isEmpty)
    }
  }

  @available(macOS 26, *)
  @Test func stoppedContainersKeepTheirNetworkNamesButReleaseDisksAndPorts() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let alias = "lifecycle-web-1"
    try """
    {"id":"other-web","configuration":{
      "networks":[{"network":"other","options":{"aliases":["\(alias.uppercased())."]}}],
      "mounts":[{"type":{"volume":{"name":"existing"}},"options":[]}],
      "publishedPorts":[{"hostPort":41000,"proto":"tcp"}]
    },"status":{"state":"stopped"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/other-web.json"),
      atomically: true, encoding: .utf8)
    try fixture.writeProject("services: {web: {image: 'alpine:web'}}")
    for invocation in [
      ["create"], ["up", "-d"], ["run", "--name", alias, "--use-aliases", "web", "true"],
    ] {
      let result = try fixture.invoke(invocation)
      #expect(result.status == 1)
      #expect(result.error.contains(alias))
      #expect(result.error.contains("other-web"))
      #expect(try fixture.takeActions().isEmpty)
    }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          container_name: lifecycle-web-replacement
          ports: ["41000:80"]
          volumes: ["data:/cache"]
      volumes:
        data: {name: existing}
      """)
    try fixture.succeeds(["--dry-run", "up", "-d"])
  }

  @available(macOS 26, *)
  @Test func sharedAliasesFollowRunningReplicasAndOneOffs() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared", "private"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          networks: {shared: {aliases: [schema, SCHEMA]}}
        backup:
          image: alpine:db
          networks: {shared: {aliases: [schema], use_service_name_alias: false}}
        web:
          image: alpine:web
          networks: [shared]
          links: [db:database]
        isolated:
          image: alpine:web
          networks: [private]
          links: [db:database]
      networks:
        shared: {external: true}
        private: {external: true}
      """)
    try fixture.succeeds(["create"])
    #expect(try fixture.addresses("schema", in: "lifecycle-web-1").isEmpty)
    try fixture.succeeds(["up", "-d", "--scale", "db=2"])
    let first = try fixture.address("lifecycle-db-1")
    let second = try fixture.address("lifecycle-db-2")
    let backup = try fixture.address("lifecycle-backup-1")
    #expect(try fixture.addresses("schema", in: "lifecycle-web-1") == [first, second, backup])
    #expect(try fixture.addresses("db", in: "lifecycle-web-1") == [first, second])
    #expect(try fixture.addresses("database", in: "lifecycle-web-1") == [first, second])
    #expect(try fixture.addresses("backup", in: "lifecycle-web-1").isEmpty)
    #expect(try fixture.addresses("schema", in: "lifecycle-isolated-1").isEmpty)
    #expect(try fixture.addresses("database", in: "lifecycle-isolated-1").isEmpty)

    try fixture.succeeds(["run", "-d", "-T", "--no-deps", "--name", "plain-run", "db", "true"])
    let plain = try fixture.address("plain-run")
    #expect(try fixture.addresses("plain-run", in: "lifecycle-web-1") == [plain])
    #expect(try fixture.addresses("schema", in: "lifecycle-web-1") == [first, second, backup])
    try fixture.succeeds(
      ["run", "-d", "-T", "--no-deps", "--use-aliases", "--name", "alias-run", "db", "true"])
    let alias = try fixture.address("alias-run")
    #expect(
      try fixture.addresses("schema", in: "lifecycle-web-1") == [first, second, backup, alias])
    #expect(try fixture.addresses("db", in: "lifecycle-web-1") == [first, second, alias])
    #expect(try fixture.addresses("database", in: "lifecycle-web-1") == [first, second])

    try fixture.succeeds(["stop", "db"])
    #expect(try fixture.addresses("schema", in: "lifecycle-web-1") == [backup, alias])
    #expect(try fixture.addresses("database", in: "lifecycle-web-1").isEmpty)
    try fixture.succeeds(["up", "-d", "--force-recreate", "--no-deps", "db"])
    let replacement = try fixture.address("lifecycle-db-1")
    #expect(replacement != first)
    #expect(try fixture.addresses("database", in: "lifecycle-web-1") == [replacement])
    #expect(try fixture.addresses("schema", in: "lifecycle-web-1") == [replacement, backup, alias])
  }

  @available(macOS 26, *)
  @Test func externalAliasesFollowForeignLifecycleOnTheSharedNetwork() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared", "private"])
    try Data().write(to: fixture.directory.appendingPathComponent("hosts-observer-fixture"))
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          networks: {shared: {aliases: [database]}, private: {aliases: [private-db]}}
        web:
          image: alpine:web
          networks: [shared]
        isolated:
          image: alpine:web
          networks: [private]
      networks:
        shared: {external: true}
        private: {external: true}
      """)
    defer {
      try? fixture.succeeds(["-p", "foreign", "down", "--remove-orphans"])
      try? fixture.succeeds(["down", "--remove-orphans"])
    }
    try fixture.succeeds(["up", "-d", "web", "isolated"])
    let consumer = "lifecycle-web-1"
    let isolated = "lifecycle-isolated-1"
    try fixture.succeeds(["-p", "foreign", "up", "-d", "db"])
    let first = try fixture.address("foreign-db-1", network: "shared")
    try fixture.expectAddresses([first], for: "database", in: consumer)
    #expect(try fixture.addresses("private-db", in: consumer).isEmpty)
    #expect(try fixture.addresses("database", in: isolated).isEmpty)
    try fixture.expectAddresses(
      [fixture.address("foreign-db-1", network: "private")], for: "private-db", in: isolated)
    try fixture.succeeds(["-p", "foreign", "up", "-d", "--force-recreate", "db"])
    let replacement = try fixture.address("foreign-db-1", network: "shared")
    #expect(replacement != first)
    try fixture.expectAddresses([replacement], for: "database", in: consumer)
    try fixture.succeeds(["-p", "foreign", "stop", "db"])
    try fixture.expectAddresses([], for: "database", in: consumer)

    try fixture.withMismatchedPublisherIdentity("foreign-db-1") {
      try fixture.succeeds(["-p", "other", "up", "-d", "db"])
      defer { try? fixture.succeeds(["-p", "other", "down"]) }
      let other = try fixture.address("other-db-1", network: "shared")
      try fixture.expectAddresses([other], for: "database", in: consumer)
      try fixture.succeeds(["-p", "other", "rm", "--force", "--stop", "db"])
      try fixture.expectAddresses([], for: "database", in: consumer)
    }
  }

  @available(macOS 26, *)
  @Test(arguments: [false, true])
  func scheduledGuestsFollowForeignAliases(_ recover: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared"])
    try Data().write(to: fixture.directory.appendingPathComponent("hosts-observer-fixture"))
    let foreignFile = fixture.directory.appendingPathComponent("foreign.yaml")
    try """
    services:
      db:
        image: alpine:db
        networks: {shared: {aliases: [database]}}
      web:
        image: alpine:web
        networks: [shared]
    networks:
      shared: {external: true}
    """.write(to: foreignFile, atomically: true, encoding: .utf8)
    let foreign = ["-p", "foreign", "-f", foreignFile.path]
    defer { try? fixture.succeeds(foreign + ["down", "--remove-orphans"]) }
    try fixture.succeeds(foreign + ["up", "-d", "web"])

    let id = fixture.scheduledJobID
    defer {
      try? fixture.releaseDetachedRun(id, code: 17)
      try? fixture.succeeds(["down", "--remove-orphans"])
    }
    let missed = Date.now.addingTimeInterval(-180)
    let cron = try fixture.missedSchedule(missed)
    try fixture.writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          networks: {shared: {aliases: [backup-alias]}}
          triggers: {schedule: [{cron: "\(cron)"}]}
      networks:
        shared: {external: true}
      """)
    if recover {
      try Data().write(to: fixture.directory.appendingPathComponent("observe-existing-job"))
    }
    try fixture.recoverSchedules(missed)
    _ = try fixture.waitForAction(prefix: "start \(id)")
    let consumer = "foreign-web-1"
    let address = try fixture.address(id, network: "shared")
    try fixture.expectAddresses([address], for: id, in: consumer)
    #expect(try fixture.addresses("backup", in: consumer).isEmpty)
    #expect(try fixture.addresses("backup-alias", in: consumer).isEmpty)
    if recover {
      let observed = fixture.scheduledHostsSettings.deletingLastPathComponent()
        .appendingPathComponent("observed.json")
      try FileManager.default.removeItem(at: observed)
      try fixture.restartBackupSchedule()
    }

    try fixture.succeeds(foreign + ["up", "-d", "db"])
    let publisher = "foreign-db-1"
    let initial = try fixture.address(publisher, network: "shared")
    try fixture.expectAddresses([initial], for: "database", in: id)
    try fixture.expectAddresses([initial], for: "database", in: consumer)
    try fixture.expectAddresses([address], for: id, in: consumer)
    try fixture.succeeds(foreign + ["up", "-d", "--force-recreate", "db"])
    let replacement = try fixture.address(publisher, network: "shared")
    #expect(replacement != initial)
    try fixture.expectAddresses([replacement], for: "database", in: id)
    try fixture.succeeds(foreign + ["stop", "db"])
    try fixture.expectAddresses([], for: "database", in: id)

    try fixture.releaseDetachedRun(id, code: 17)
    try fixture.expectAddresses([], for: id, in: consumer)
  }

  @available(macOS 26, *)
  private func withScheduledHostConsumer(
    _ check: (LifecycleFixture, [String], String) throws -> Void
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let file = fixture.directory.appendingPathComponent("foreign.yaml")
    let foreign = ["-p", "foreign", "-f", file.path]
    let consumer = "foreign-web-1"
    defer {
      for project in [[], foreign] {
        do {
          try fixture.succeeds(project + ["down", "--remove-orphans"])
        } catch {
          Issue.record(error)
        }
      }
      #expect((try? fixture.containerIDs().isEmpty) == true)
    }

    try fixture.putNetworks(["shared"])
    for marker in ["hosts-observer-fixture", "trace-scheduled-hosts-consumer"] {
      try Data().write(to: fixture.directory.appendingPathComponent(marker))
    }
    try """
    services:
      web:
        image: alpine:web
        networks: [shared]
    networks:
      shared: {external: true}
    """.write(to: file, atomically: true, encoding: .utf8)
    try fixture.succeeds(foreign + ["up", "-d", "web"])
    _ = try fixture.waitForAction(prefix: "scheduled hosts consumer refresh")
    try check(fixture, foreign, consumer)
  }

  @available(macOS 26, *)
  @Test(arguments: [false, true])
  func restartingScheduleWithdrawsForeignHostnameForAnAlreadyExitedJob(removed: Bool) throws {
    try withScheduledHostConsumer { fixture, _, consumer in
      let id = fixture.scheduledJobID
      defer { try? fixture.releaseDetachedRun(id, code: 17) }
      try Data().write(to: fixture.directory.appendingPathComponent("observe-existing-job"))
      try fixture.startScheduledHostPublisher()
      _ = try fixture.waitForAction(prefix: "start \(id)")
      let address = try fixture.address(id, network: "shared")
      try fixture.expectAddresses([address], for: id, in: consumer)

      try fixture.restartBackupSchedule {
        try fixture.releaseDetachedRun(id, code: 17)
        let exited = try fixture.waitForOneOff(id) { $0["State"] == "exited" }
        try #require(exited["State"] == "exited")
        if removed {
          try FileManager.default.removeItem(
            at: fixture.directory.appendingPathComponent("records/\(id).json"))
        }
      }
      try fixture.expectAddresses([], for: id, in: consumer)
    }
  }

  @available(macOS 26, *)
  @Test func scheduledJobWithdrawsForeignHostnameBeforeAttachmentExits() throws {
    try withScheduledHostConsumer { fixture, _, consumer in
      let missedFire = Date.now.addingTimeInterval(-180)
      let schedule = try fixture.missedSchedule(missedFire)
      try fixture.writeProject(
        """
        jobs:
          prepare:
            image: alpine:db
            networks: [shared]
            triggers: {manual: true}
          backup:
            image: alpine:db
            network_mode: none
            depends_on: {prepare: {condition: service_completed_successfully}}
            triggers: {schedule: ["\(schedule)"]}
        networks:
          shared: {external: true}
        """)
      try fixture.recoverSchedules(missedFire)
      _ = try fixture.waitForAction(prefix: "start lifecycle-prepare-job-")
      let id = try #require(
        try fixture.containerIDs().first { $0.hasPrefix("lifecycle-prepare-job-") })
      defer { try? fixture.releaseDetachedRun(id, code: 17) }
      let address = try fixture.address(id, network: "shared")
      try fixture.expectAddresses([address], for: id, in: consumer)
      try fixture.expectWithdrawalWhileAttached(id, in: consumer)
      try fixture.releaseDetachedRun(id, code: 17)
      let result = try fixture.waitForOneOff(id) { $0["ExitCode"].int == 17 }
      #expect(result["ExitCode"].int == 17)
    }
  }

  @available(macOS 26, *)
  @Test(arguments: [0, 17], [false, true])
  func scheduledJobWithdrawsForeignHostnameAfterMissingStartup(
    exitCode: Int, stopBeforeDetach: Bool
  ) throws {
    try withScheduledHostConsumer { fixture, foreign, consumer in
      let id = fixture.scheduledJobID
      defer { try? fixture.releaseDetachedRun(id, code: exitCode) }
      try FileManager.default.removeItem(
        at: fixture.directory.appendingPathComponent("hosts-observer-fixture"))
      for marker in [
        "one-off-health-fixture", "scheduled-health-peers-held",
        "reject-scheduled-health-inventory",
      ] {
        try Data().write(to: fixture.directory.appendingPathComponent(marker))
      }
      try fixture.startScheduledHostPublisher()
      _ = try fixture.waitForAction(prefix: "reject scheduled backup inventory")
      let address = try fixture.address(id, network: "shared")
      try fixture.succeeds(foreign + ["up", "-d", "web"])
      try #require(try fixture.addresses(id, in: consumer) == [address])

      if stopBeforeDetach { try fixture.expectWithdrawalWhileAttached(id, in: consumer) }
      try fixture.releaseDetachedRun(id, code: exitCode)
      if exitCode == 0 {
        _ = try fixture.waitForAction(prefix: "delete \(id)")
        try #require(try fixture.waitForOneOff(id) { $0.isNull }.isNull)
        try #require(try !fixture.containerIDs().contains(id))
      } else {
        let result = try fixture.waitForOneOff(id) { $0["ExitCode"].int == exitCode }
        try #require(result["State"] == "exited" && result["ExitCode"].int == exitCode)
      }
      try fixture.expectAddresses([], for: id, in: consumer)
    }
  }

  @available(macOS 26, *)
  @Test(arguments: [false, true])
  func foreignOneOffAliasesRecoverAfterATemporaryInventoryFailure(omitConsumerOnWithdrawal: Bool)
    throws
  {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared"])
    try Data().write(to: fixture.directory.appendingPathComponent("hosts-observer-fixture"))
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          networks: {shared: {aliases: [database]}}
        web:
          image: alpine:web
          networks: [shared]
      networks:
        shared: {external: true}
      """)
    let retry = fixture.directory.appendingPathComponent("reject-hosts-inventory")
    let transient = "gap4-foreign-run"
    defer {
      try? fixture.releaseDetachedRun(transient, code: 0)
      try? fixture.succeeds(["down", "--remove-orphans"])
    }
    try fixture.succeeds(["up", "-d", "web"])
    try fixture.succeeds(["-p", "foreign", "up", "-d", "db"])
    defer { try? fixture.succeeds(["-p", "foreign", "down", "--remove-orphans"]) }
    let consumer = "lifecycle-web-1"
    let service = try fixture.address("foreign-db-1", network: "shared")
    try fixture.expectAddresses([service], for: "database", in: consumer)

    try Data().write(to: retry)
    try fixture.succeeds(
      [
        "-p", "foreign", "run", "-d", "-T", "--rm", "--no-deps", "--use-aliases", "--name",
        transient, "db",
      ])
    _ = try fixture.waitForAction(prefix: "reject hosts inventory")
    let oneOff = try fixture.address(transient, network: "shared")
    try fixture.expectAddresses([service, oneOff], for: "database", in: consumer)
    try #require(try fixture.addresses("database", in: consumer) == [service, oneOff])
    if omitConsumerOnWithdrawal {
      try Data().write(to: fixture.directory.appendingPathComponent("omit-hosts-consumer"))
    }
    try fixture.releaseDetachedRun(transient, code: 0)
    if omitConsumerOnWithdrawal {
      _ = try fixture.waitForAction(prefix: "omit running hosts consumer")
    }
    try fixture.expectAddresses([service], for: "database", in: consumer)
    #expect(try fixture.record(consumer)["status"]["state"] == "running")
  }

  @available(macOS 26, *)
  @Test(arguments: [false, true])
  func attachedAutoRemovalWithdrawsForeignAliasesAfterTheNativeRecordDisappears(
    missedStart: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared"])
    try Data().write(to: fixture.directory.appendingPathComponent("hosts-observer-fixture"))
    try Data().write(to: fixture.directory.appendingPathComponent("delay-hosts-run-removal"))
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          networks: {shared: {aliases: [database]}}
        web:
          image: alpine:web
          networks: [shared]
      networks:
        shared: {external: true}
      """)
    try fixture.succeeds(["up", "-d", "web"])
    defer { try? fixture.succeeds(["down", "--remove-orphans"]) }
    let id = "gap4-attached-hosts"
    let record = fixture.directory.appendingPathComponent("records/\(id).json")
    let invocation = try fixture.launch(
      [
        "-p", "foreign", "run", "-T", "--rm", "--no-deps", "--use-aliases", "--name", id, "db",
      ], environment: missedStart ? ["COMPOSE_TEST_MISS_ATTACHED_START": "1"] : [:],
      capture: "foreign-")
    defer {
      if invocation.child.isRunning {
        try? fixture.releaseDetachedRun(id, code: 0)
        try? FileManager.default.removeItem(at: record)
        _ = try? fixture.result(invocation, timeout: .seconds(6))
      }
    }
    _ = try fixture.waitForAction(prefix: "running attached hosts fixture")
    if missedStart {
      _ = try fixture.waitForAction(prefix: "missed attached hosts start")
      try fixture.succeeds(["up", "-d", "web"])
    }
    let address = try fixture.address(id, network: "shared")
    try fixture.expectAddresses([address], for: "database", in: "lifecycle-web-1")
    try fixture.releaseDetachedRun(id, code: 0)
    _ = try fixture.waitForAction(prefix: "delaying attached hosts removal")

    let stale = fixture.directory.appendingPathComponent("saw-pending-hosts-removal")
    let deadline = DispatchTime.now() + .seconds(1)
    let poll = DispatchSemaphore(value: 0)
    while !FileManager.default.fileExists(atPath: stale.path) && .now() < deadline {
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(20)))
    }
    try FileManager.default.removeItem(at: record)
    let result = try fixture.result(invocation, timeout: .seconds(6))
    try #require(result.status == 0, Comment(rawValue: result.error))
    try fixture.expectAddresses([], for: "database", in: "lifecycle-web-1")
  }

  @available(macOS 26, *)
  @Test func externalLinksResolveOnlyNamedPeersOnSharedNetworks() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared", "private", "egress"])
    let peers: [String: [Value]] = [
      "gap4-native": [
        ["network": "shared", "ipv4Address": "10.90.1.100/24"],
        ["network": "private", "ipv4Address": "10.90.2.100/24"],
      ],
      "gap4-bare": [["network": "shared", "ipv4Address": "10.90.1.101/24"]],
      "gap4-unlinked": [["network": "shared", "ipv4Address": "10.90.1.102/24"]],
    ]
    for (id, networks) in peers {
      let record: Value = [
        "id": .string(id), "configuration": ["labels": [:]],
        "status": ["state": "running", "networks": .array(networks)],
      ]
      try record.json().write(
        to: fixture.directory.appendingPathComponent("records/\(id).json"), atomically: true,
        encoding: .utf8)
    }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          container_name: gap4-foreign-db
          networks: {shared: {aliases: [foreign-network-alias]}}
        web:
          image: alpine:web
          networks: [shared]
          external_links:
            - gap4-native:native-db
            - gap4-native:overridden-db
            - gap4-bare
            - gap4-foreign-db:foreign-db
          extra_hosts: {overridden-db: 192.0.2.55}
        isolated:
          image: alpine:web
          networks: [egress]
          external_links: [gap4-native:native-db, gap4-foreign-db:foreign-db]
      networks:
        shared: {external: true}
        egress: {external: true}
      """)
    try fixture.succeeds(["-p", "gap4-foreign", "up", "-d", "db"])
    try fixture.succeeds(["-p", "gap4-consumer", "up", "-d", "web", "isolated"])
    let web = "gap4-consumer-web-1"
    let isolated = "gap4-consumer-isolated-1"
    #expect(try fixture.addresses("native-db", in: web) == ["10.90.1.100"])
    #expect(try fixture.addresses("overridden-db", in: web) == ["192.0.2.55"])
    #expect(try fixture.addresses("gap4-bare", in: web) == ["10.90.1.101"])
    #expect(try fixture.addresses("gap4-native", in: web).isEmpty)
    #expect(try fixture.addresses("gap4-unlinked", in: web).isEmpty)
    let foreignAddress = try fixture.address("gap4-foreign-db", network: "shared")
    #expect(try fixture.addresses("foreign-db", in: web) == [foreignAddress])
    #expect(try fixture.addresses("foreign-network-alias", in: web) == [foreignAddress])
    #expect(try fixture.addresses("native-db", in: isolated).isEmpty)
    #expect(try fixture.addresses("foreign-db", in: isolated).isEmpty)

    try fixture.succeeds(["-p", "gap4-foreign", "stop", "db"])
    try fixture.succeeds(["-p", "gap4-consumer", "up", "-d", "web"])
    #expect(try fixture.addresses("foreign-db", in: web).isEmpty)
    #expect(try fixture.addresses("native-db", in: web) == ["10.90.1.100"])
  }

  @available(macOS 26, *)
  @Test func defaultGuestHostnameResolvesLocallyWithoutCreatingAnAliasForPeers() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared"])
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          container_name: front.example
          networks: [shared]
        client:
          image: alpine:db
          networks: [shared]
      networks:
        shared: {external: true}
      """)
    try fixture.succeeds(["up", "-d"])
    let address = try fixture.address("front.example", network: "shared")
    #expect(try fixture.addresses("front", in: "front.example") == [address])
    #expect(try fixture.addresses("front.example", in: "lifecycle-client-1") == [address])
    #expect(try fixture.addresses("front", in: "lifecycle-client-1").isEmpty)
  }

  @available(macOS 26, *)
  @Test func hostGatewayFollowsGatewayPriorityAndLiteralHostsOverrideAliases() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putNetworks(["shared", "egress"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          networks: {shared: {aliases: [database]}}
        web:
          image: alpine:web
          mac_address: "02:42:ac:11:00:02"
          networks:
            shared: {priority: 100}
            egress: {gw_priority: 1}
          extra_hosts:
            mac-host: host-gateway
            DATABASE: 192.0.2.12
      networks:
        shared: {external: true}
        egress: {external: true}
      """)
    try fixture.succeeds(["up", "-d"])
    let web = try fixture.record("lifecycle-web-1")
    #expect(
      web["configuration"]["networks"].array.map { $0["network"].string } == ["egress", "shared"])
    #expect(
      web["configuration"]["networks"].array.last?["options"]["macAddress"].string
        == "02:42:ac:11:00:02")
    #expect(try fixture.addresses("mac-host", in: "lifecycle-web-1") == ["10.90.3.1"])
    #expect(try fixture.addresses("database", in: "lifecycle-web-1") == ["192.0.2.12"])
  }

  @Test func hostGatewayRequiresANetwork() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: none
          extra_hosts: [local:host-gateway]
      """)
    let result = try fixture.invoke(["up", "-d"])
    #expect(result.status == 1)
    #expect(result.error.contains("host-gateway requires a network attachment"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @available(macOS 26, *)
  @Test func portConflictsAreReportedBeforeResourceCreation() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          ports: ['127.0.0.1:41000:80']
        web:
          image: alpine:web
          ports: ['127.0.0.1:41000:80']
      """)
    let result = try fixture.invoke(["up", "-d"])
    #expect(result.status == 1)
    #expect(result.error.contains("host port 127.0.0.1:41000/tcp"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: [
    ("stop", "stop"), ("restart", "stop"), ("restart", "start"),
    ("down", "stop"), ("down", "delete"), ("rm", "delete"), ("rm", "stop"),
  ])
  func concurrentRemovalLeavesOtherReplicasManageable(command: String, operation: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start: [{command: [prepare], per_replica: true}]
          post_start: [{command: [warmup]}]
          configs: [settings]
      configs:
        settings: {content: staged-value}
      """)
    let removed = "lifecycle-db-2"
    let survivor = "lifecycle-db-1"
    let removes = command == "down" || command == "rm"
    let setup = operation == "delete" ? ["create"] : ["up", "-d"]
    try fixture.succeeds(setup + ["--scale", "db=2"])
    #expect(try fixture.stagedRunValues(removed) == ["staged-value"])
    #expect(try fixture.stagedRunValues(survivor) == ["staged-value"])
    _ = try fixture.takeActions()
    try Data("remove".utf8).write(
      to: fixture.directory.appendingPathComponent("\(operation)-\(removed).race"))
    let args = command == "rm" ? ["rm", "-f", "--stop"] : [command]
    let result = try fixture.invoke(["--progress", "json", "--parallel", "1"] + args)
    #expect(result.status == 0, Comment(rawValue: result.error))
    let events = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    let finished = events.filter { $0["status"] == "Done" }
    let missing = finished.filter { $0["id"].string == "Container \(removed)" }
    #expect(missing.last?["text"] == "Skipped")
    #expect(!missing.contains { $0["text"] == "Started" })
    let other = finished.last { $0["id"].string == "Container \(survivor)" }
    let expectedAction: Value = removes ? "Removed" : command == "restart" ? "Started" : "Stopped"
    #expect(other?["text"] == expectedAction)
    #expect(!events.contains { $0["status"] == "Error" })
    let actions = try fixture.takeActions()
    #expect(actions.contains("\(operation) \(removed)"))
    #expect(!actions.contains { $0.hasPrefix("exec ") && $0.contains(removed) })
    #expect(try fixture.containerIDs() == (removes ? [] : [survivor]))
    #expect(try fixture.stagedRunValues(removed).isEmpty)
    #expect(try fixture.stagedRunValues(survivor) == (removes ? [] : ["staged-value"]))
    if !removes {
      let expected: Value = command == "restart" ? "running" : "stopped"
      #expect(try fixture.record(survivor)["status"]["state"] == expected)
    }
    if command == "restart" {
      #expect(actions.contains { $0.hasPrefix("exec ") && $0.contains(survivor) })
      #expect(actions.contains("start \(removed)") == (operation == "start"))
    }
  }

  @Test(arguments: [
    ("stop", "stop", "keep"), ("restart", "start", "keep"), ("down", "delete", "keep"),
    ("restart", "stop", "replace"), ("restart", "start", "replace"), ("rm", "delete", "replace"),
    ("start", "start", "remove"), ("up", "stop", "remove"), ("stop", "stop", "offline"),
  ])
  func lifecycleFailureNeedsConfirmedRemoval(command: String, operation: String, race: String)
    throws
  {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = "lifecycle-db-1"
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, configs: [settings]}
      configs:
        settings: {content: staged-value}
      """)
    let setup = operation == "stop" ? ["up", "-d"] : ["create"]
    try fixture.succeeds(setup + ["db"])
    _ = try fixture.takeActions()
    try Data(race.utf8).write(
      to: fixture.directory.appendingPathComponent("\(operation)-\(id).race"))
    let args =
      command == "rm"
      ? ["rm", "-f"] : command == "up" ? ["up", "-d", "--force-recreate"] : [command]
    let result = try fixture.invoke(args + ["db"])
    #expect(result.status != 0, Comment(rawValue: result.error))
    #expect(try fixture.takeActions() == ["\(operation) \(id)"])
    if race == "replace" {
      #expect(try fixture.record(id)["configuration"]["labels"][Label.project] == "foreign")
    }
    if race == "keep" { #expect(try fixture.containerIDs() == [id]) }
    #expect(try fixture.stagedRunValues(id) == ["staged-value"])
  }

  @Test(arguments: [("remove", 0), ("keep", 46), ("replace", 1), ("offline", 96)])
  func restartObservesExternalCompletionWithoutMixingDiagnosticsIntoJSON(
    race: String, status: Int
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          depends_on:
            db: {condition: service_completed_successfully, required: false}
      """)
    let id = "lifecycle-db-1"
    let external: Value = [
      "id": .string(id), "status": ["state": "stopped"],
      "configuration": [
        "labels": [Label.project: "lifecycle", Label.service: "db", Label.hash: "prior-config"]
      ],
    ]
    try external.json().write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"), atomically: true,
      encoding: .utf8)
    try Data(race.utf8).write(to: fixture.directory.appendingPathComponent("start-\(id).race"))
    let result = try fixture.invoke(["--progress=json", "restart"])
    #expect(result.output.isEmpty)
    #expect(result.status == status)
    #expect(try fixture.takeActions() == ["start \(id)"])
    let events = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    let progress = events.filter { $0["id"].string == "Container \(id)" }
    #expect(
      progress.map { $0["text"].string } == ["Starting", race == "remove" ? "Skipped" : "Error"])
  }

  @Test(arguments: [
    ("-1s", "-1", false), ("-1500ms", "-1", true), ("-2500ms", "-2", true),
    ("-2147483647.999999999s", "-2147483648", true),
    ("-2147483649s", "-2147483649", true), ("2147483648s", "2147483648", false),
    ("9223372036854775807ns", "9223372036", true),
  ])
  func stopsBySignalWithTheSavedServiceGracePeriod(
    _ duration: String, seconds: String, inventoryOnly: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = "lifecycle-db-1"
    func configure(_ grace: String, signal: String) throws {
      try fixture.writeProject(
        """
        services:
          db:
            image: alpine:db
            network_mode: none
            stop_grace_period: \(grace)
            stop_signal: \(signal)
        """)
    }
    try configure(duration, signal: "SIGUSR1")
    try fixture.succeeds(["create", "db"])
    var record = try fixture.record(id)
    #expect(record["configuration"]["labels"][Label.stopTimeout].string == seconds)
    record["status"]["state"] = "running"
    let recordFile = fixture.directory.appendingPathComponent("records/\(id).json")
    let projectArguments = inventoryOnly ? ["-p", "lifecycle"] : ["-f", "compose.yaml"]
    if inventoryOnly {
      let composeFile = fixture.directory.appendingPathComponent("compose.yaml")
      try FileManager.default.removeItem(at: composeFile)
    } else {
      try configure("3s", signal: "SIGINT")
    }
    try Data().write(to: fixture.directory.appendingPathComponent("finish-on-stop-signal"))

    _ = try fixture.takeActions()
    try record.json().write(to: recordFile, atomically: true, encoding: .utf8)
    try fixture.succeeds(projectArguments + ["stop", "--timeout", "2", "db"])
    #expect(try fixture.takeActions() == ["stop \(id)"])
    #expect(try fixture.record(id)["status"]["state"] == "stopped")
    let stopArguments = fixture.directory.appendingPathComponent("stop-arguments")
    let expectedArguments = "--time 2 --signal SIGUSR1 -- \(id)\n"
    #expect(
      try String(contentsOf: stopArguments, encoding: .utf8) == expectedArguments)

    try record.json().write(to: recordFile, atomically: true, encoding: .utf8)
    try fixture.succeeds(projectArguments + ["stop", "db"])
    let actions = try fixture.takeActions()
    #expect(actions == ["kill SIGUSR1 \(id)", "running after stop signal \(id)"])
    #expect(try fixture.record(id)["status"]["state"] == "stopped")
  }

  @Test(arguments: [("stop", "-1"), ("restart", "2147483648")])
  func removalDuringSignalBasedStopSkipsTheMissingReplica(command: String, timeout: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, configs: [settings]}
      configs:
        settings: {content: staged-value}
      """)
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    let id = "lifecycle-db-1"
    #expect(try fixture.stagedRunValues(id) == ["staged-value"])
    try Data("remove".utf8).write(to: fixture.directory.appendingPathComponent("kill-\(id).race"))
    let result = try fixture.invoke(["--progress=json", command, "--timeout", timeout])
    #expect(result.status == 0, Comment(rawValue: result.error))
    let events = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(events.map { $0["text"].string } == ["Stopping", "Skipped"])
    #expect(try fixture.containerIDs().isEmpty)
    #expect(try fixture.stagedRunValues(id).isEmpty)
  }

  @Test func leavesSharedNetworkAndSelectedContainersInPlaceUntilAllConsumersMigrate() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    func project(_ network: String, _ generation: String) throws {
      try fixture.writeProject(
        """
        services:
          db: {image: 'alpine:db', networks: [lan]}
          web: {image: 'alpine:web', networks: [lan]}
        networks:
          lan: {name: \(network), labels: {generation: \(generation)}}
        """)
    }
    func provision(_ names: [String]) throws {
      let entries: [Value] = try names.map { name in
        let generation: Value = name == "original" ? "old" : "changed"
        let definition: Value = [
          "name": .string(name), "ipam": [:], "labels": ["generation": generation],
        ]
        return [
          "id": .string(name),
          "configuration": [
            "creationDate": "2026-01-01T00:00:00Z",
            "labels": [
              Label.project: "lifecycle", Label.network: "lan", "generation": generation,
              Label.hash: .string(digest(try definition.json())),
            ],
          ],
          "status": ["ipv4Gateway": "10.90.1.1"],
        ]
      }
      try Value.array(entries).json().write(
        to: fixture.directory.appendingPathComponent("networks.json"), atomically: true,
        encoding: .utf8)
    }
    try project("original", "old")
    try provision(["original"])
    try fixture.succeeds(["create"])
    _ = try fixture.takeActions()
    try project("original", "changed")
    let isolated = try fixture.invoke(["create", "web"])
    try #require(isolated.status == 0, Comment(rawValue: isolated.error))
    #expect(isolated.error.contains("outside the current selection"))
    #expect(try fixture.takeActions().isEmpty)
    let conflict = try fixture.invoke(["create"])
    #expect(conflict.status != 0 && conflict.error.contains("--force-recreate"))
    #expect(try fixture.takeActions().isEmpty)

    try project("replacement", "changed")
    try provision(["original", "replacement"])
    try fixture.succeeds(["create", "web"])
    #expect(try fixture.takeActions() == ["delete lifecycle-web-1", "create lifecycle-web-1"])
    try fixture.succeeds(["create", "db"])
    #expect(
      try fixture.takeActions() == [
        "delete lifecycle-db-1", "create lifecycle-db-1", "network delete original",
      ])
  }

  @Test(arguments: [
    "external", "unused", "ambiguous", "foreign", "missing-hash", "replaced", "busy", "failed",
  ])
  func onlyCleansUpUnambiguousOwnedNetworksAfterMigration(_ mode: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let retained =
      mode == "external"
      ? "other: {name: original, external: true}"
      : (mode == "unused" ? "other: {name: original}" : "")
    try fixture.writeProject(
      """
      services:
        web: {image: 'alpine:web', networks: [lan]}
      networks:
        lan: {name: replacement}
        \(retained)
      """)
    func network(_ name: String) throws -> Value {
      let definition: Value = ["name": .string(name), "ipam": [:]]
      return [
        "id": .string(name),
        "configuration": [
          "creationDate": "2026-01-01T00:00:00Z",
          "labels": [
            Label.project: "lifecycle", Label.network: "lan",
            Label.hash: .string(digest(try definition.json())),
          ],
        ],
        "status": ["ipv4Gateway": "10.90.1.1"],
      ]
    }
    func write(_ value: Value, to file: String) throws {
      try value.json().write(
        to: fixture.directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }
    var original = try network("original")
    if mode == "foreign" { original["configuration"]["labels"][Label.project] = "other" }
    if mode == "missing-hash" { original["configuration"]["labels"][Label.hash] = .null }
    let replacement = try network("replacement")
    var networks = [original, replacement]
    if mode == "ambiguous" { networks.append(try network("older")) }
    try write(.array(networks), to: "networks.json")
    if mode == "replaced" {
      original["configuration"]["creationDate"] = "2026-01-02T00:00:00Z"
      try write(.array([original, replacement]), to: "networks-after-create.json")
    }
    if mode == "busy" {
      try write(
        [
          "id": "outside", "configuration": ["networks": [["network": "original"]]],
          "status": ["state": "stopped"],
        ], to: "records/outside.json")
    }
    if mode == "failed" {
      try Data().write(to: fixture.directory.appendingPathComponent("reject-network-delete"))
    }
    let result = try fixture.invoke(["create"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    let actions = try fixture.takeActions()
    if mode == "failed" {
      #expect(actions == ["create lifecycle-web-1", "network delete original"])
      #expect(result.error.contains("could not remove renamed network original"))
    } else {
      #expect(actions == ["create lifecycle-web-1"])
    }
    let record = try fixture.record("lifecycle-web-1")
    #expect(record["configuration"]["networks"].array.map { $0["network"] } == ["replacement"])
  }

  @Test func reusesUnchangedReplicasAndScalesWithoutTouchingDependencies() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "web"])
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-db-1", "create lifecycle-web-1", "start lifecycle-db-1",
        "start lifecycle-web-1",
      ])
    try fixture.succeeds(["up", "-d", "web"])
    #expect(try fixture.takeActions().isEmpty)

    try fixture.succeeds(["scale", "--no-deps", "web=2"])
    #expect(try fixture.takeActions() == ["create lifecycle-web-2", "start lifecycle-web-2"])
    try fixture.succeeds(["scale", "--no-deps", "web=0"])
    #expect(
      try fixture.takeActions() == [
        "stop lifecycle-web-2", "delete lifecycle-web-2", "stop lifecycle-web-1",
        "delete lifecycle-web-1",
      ])
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
  }

  @Test(arguments: [
    ("{mode: global}", "deploy.mode", 1),
    ("{mode: global, replicas: 2}", "deploy.mode", 2),
    ("{mode: global, replicas: 0}", "deploy.mode", 0),
    ("{placement: {constraints: [node.role==worker]}}", "deploy.placement.constraints", 1),
    (
      "{placement: {preferences: [{spread: node.labels.zone}]}}", "deploy.placement.preferences", 1
    ),
    (
      "{replicas: 2, placement: {max_replicas_per_node: 1}}",
      "deploy.placement.max_replicas_per_node", 2
    ),
  ])
  func warnsAboutSwarmSchedulingAndCreatesRequestedReplicas(
    _ deploy: String, field: String, count: Int
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: none
          deploy: \(deploy)
      """)

    let config = try fixture.invoke(["config", "--quiet"])
    try #require(config.status == 0, Comment(rawValue: config.error))
    #expect(config.error.contains("Ignoring Swarm settings: \(field)"))

    let create = try fixture.invoke(["create", "web"])
    try #require(create.status == 0, Comment(rawValue: create.error))
    #expect(create.error.contains("Ignoring Swarm settings: \(field)"))
    let expected = (0..<count).map { "lifecycle-web-\($0 + 1)" }
    #expect(try fixture.takeActions() == expected.map { "create \($0)" })
    #expect(try fixture.containerIDs() == expected)
  }

  @Test func scalesAndRestartsExistingReplicasWithSwarmSchedulingSettings() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: none
          scale: 1
          deploy:
            mode: global
            replicas: 1
            placement: {max_replicas_per_node: 1}
      """)
    let warning = "Ignoring Swarm settings: deploy.mode, deploy.placement.max_replicas_per_node"
    let expected = ["lifecycle-web-1", "lifecycle-web-2"]

    let up = try fixture.invoke(["up", "-d", "--scale", "web=2"])
    try #require(up.status == 0, Comment(rawValue: up.error))
    #expect(up.error.contains(warning))
    #expect(try fixture.containerIDs() == expected)
    _ = try fixture.takeActions()

    let restart = try fixture.invoke(["restart", "web"])
    try #require(restart.status == 0, Comment(rawValue: restart.error))
    #expect(!restart.error.contains("Ignoring Swarm settings"))
    let restarted = try fixture.takeActions()
    #expect(restarted.sorted() == expected.flatMap { ["start \($0)", "stop \($0)"] }.sorted())

    let zero = try fixture.invoke(["scale", "web=0"])
    try #require(zero.status == 0, Comment(rawValue: zero.error))
    #expect(zero.error.contains(warning))
    #expect(try fixture.containerIDs().isEmpty)

    let two = try fixture.invoke(["scale", "web=2"])
    try #require(two.status == 0, Comment(rawValue: two.error))
    #expect(two.error.contains(warning))
    #expect(try fixture.containerIDs() == expected)
  }

  @Test(arguments: [
    ("container_name: fixed-web", "sets container_name"),
    ("ports: ['12345:80']", "fixed published host ports"),
  ])
  func retainsLocalScalingValidationWithSwarmPlacement(
    _ setting: String, diagnostic: String
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          \(setting)
          deploy: {mode: global, placement: {max_replicas_per_node: 1}}
      """)
    let result = try fixture.invoke(["up", "-d", "--scale", "web=2"])
    #expect(result.status == 1)
    #expect(result.error.contains(diagnostic), Comment(rawValue: result.error))
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs().isEmpty)
  }

  @Test(arguments: [
    ["up", "-d", "web"], ["create", "web"], ["scale", "--no-deps", "web=1"],
  ])
  func explicitServiceSelectionSkipsUnrelatedEnvironmentFiles(_ arguments: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, env_file: absent.env}
        web: {image: 'alpine:web', network_mode: none}
      """)
    try fixture.succeeds(arguments)
    #expect(try fixture.containerIDs() == ["lifecycle-web-1"])
    let all = try fixture.invoke(["up", "-d"])
    #expect(all.status != 0 && all.error.contains("absent.env"))
    #expect(try fixture.containerIDs() == ["lifecycle-web-1"])
  }

  @Test(arguments: [false, true])
  func runScopesEnvironmentFilesToTheTargetAndItsEnabledDependencies(_ dependsOn: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start:
            - command: [prepare]
              env_file: absent.env
        web:
          image: alpine:web
          network_mode: none
          env_file: web.env
          \(dependsOn ? "depends_on: [db]" : "")
      """)
    let envFile = fixture.directory.appendingPathComponent("web.env")
    try Data("TEST_SCOPE=ready\n".utf8).write(to: envFile)
    let run = ["run", "-T", "--name", "scope"]
    if dependsOn {
      let required = try fixture.invoke(run + ["web", "true"])
      #expect(required.status == 1 && required.error.contains("absent.env"))
      #expect(try fixture.takeActions().isEmpty)
    }
    let selected = try fixture.invoke(run + (dependsOn ? ["--no-deps"] : []) + ["web", "true"])
    #expect(selected.status == 37, Comment(rawValue: selected.error))
    #expect(try fixture.takeActions() == ["run scope true"])
    try FileManager.default.removeItem(at: envFile)
    let missingTarget = try fixture.invoke(run + ["--no-deps", "web", "true"])
    #expect(missingTarget.status == 1 && missingTarget.error.contains("web.env"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: [("stop", false), ("rm", true), ("down", true)])
  func stopsAndRemovesExistingContainersWithoutTheirEnvironmentFiles(
    _ command: String, _ removes: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        app:
          image: alpine:web
          network_mode: none
          env_file: app.env
          pre_start: [{command: [prepare]}]
      """)
    let envFile = fixture.directory.appendingPathComponent("app.env")
    try Data("TEST_SCOPE=ready\n".utf8).write(to: envFile)
    try fixture.succeeds(["create"])
    try fixture.succeeds(["start"])
    #expect(
      try fixture.takeActions() == [
        "create lifecycle-app-1", "init alpine:web prepare", "start lifecycle-app-1",
      ])
    try FileManager.default.removeItem(at: envFile)
    let listed = try fixture.invoke(["ps", "--services"])
    #expect(listed.status == 0 && listed.output == "app\n")
    try fixture.succeeds(command == "rm" ? ["rm", "--stop", "--force"] : [command])
    let stopped = ["stop lifecycle-app-1"]
    #expect(try fixture.takeActions() == stopped + (removes ? ["delete lifecycle-app-1"] : []))
    #expect(try fixture.containerIDs() == (removes ? [] : ["lifecycle-app-1"]))
  }

  @Test func psKeepsLegacyExposedPortsWhenTheContainerMatchesTheDefinition() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          network_mode: none
          env_file: web.env
          expose: ["8080"]
      """)
    let envFile = fixture.directory.appendingPathComponent("web.env")
    try Data("TEST_SCOPE=ready\n".utf8).write(to: envFile)
    try fixture.succeeds(["up", "-d"])
    let id = "lifecycle-web-1"
    var existing = try fixture.record(id)
    let labels = existing["configuration"]["labels"].object
    existing["configuration"]["labels"] = .object(labels.filter { $0.key != Label.exposedPorts })
    try existing.json().write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"),
      atomically: true, encoding: .utf8)
    let matching = try fixture.invoke(["ps", "--format", "json"])
    try #require(matching.status == 0, Comment(rawValue: matching.error))
    #expect(try Value.parseJSON(matching.output)["Ports"] == "8080/tcp")

    try FileManager.default.removeItem(at: envFile)
    let missing = try fixture.invoke(["ps", "--format", "json"])
    try #require(missing.status == 0, Comment(rawValue: missing.error))
    #expect(try Value.parseJSON(missing.output)["Ports"] == "")
  }

  @Test func noDepsAcceptsScaleOverridesForExcludedDependencies() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "--scale", "db=2", "web"])
    _ = try fixture.takeActions()
    try fixture.succeeds(["up", "-d", "--no-deps", "--scale", "db=1", "web"])
    #expect(try fixture.takeActions().isEmpty)
    #expect(
      try fixture.containerIDs() == ["lifecycle-db-1", "lifecycle-db-2", "lifecycle-web-1"])
    try fixture.succeeds(["up", "-d", "--no-deps", "--scale", "db=1", "web", "db"])
    #expect(try fixture.containerIDs() == ["lifecycle-db-1", "lifecycle-web-1"])
    let unknown = try fixture.invoke(["up", "-d", "--no-deps", "--scale", "missing=1", "web"])
    #expect(unknown.status != 0 && unknown.error.contains("no such service: missing"))
    #expect(try fixture.containerIDs() == ["lifecycle-db-1", "lifecycle-web-1"])
  }

  @Test func removeOrphansPreservesOneOffsThatHaveNotFinished() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    for (id, state, started) in [
      ("prepared", "stopped", false), ("live", "running", true), ("finished", "stopped", true),
    ] {
      var record: Value = [
        "id": .string(id),
        "configuration": [
          "labels": [
            Label.project: "lifecycle", Label.service: "db", Label.oneOff: "True",
            Label.hash: "fixture",
          ]
        ],
        "status": ["state": .string(state)],
      ]
      if started { record["status"]["startedDate"] = "2026-01-01T00:00:00Z" }
      try record.json().write(
        to: fixture.directory.appendingPathComponent("records/\(id).json"), atomically: true,
        encoding: .utf8)
    }
    try fixture.succeeds(["up", "-d", "--remove-orphans", "db"])
    #expect(try fixture.containerIDs() == ["lifecycle-db-1", "live", "prepared"])
  }

  @Test(arguments: [false, true])
  func targetedStartUsesTheDependencyClosure(_ inventoryOnly: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        cache:
          image: alpine:db
          network_mode: none
          depends_on: [db]
        web:
          image: alpine:web
          network_mode: none
          depends_on: [cache]
        peer: {image: 'alpine:web', network_mode: none}
      """)
    try fixture.succeeds(["create"])
    let initial = try fixture.containerIDs()
    _ = try fixture.takeActions()
    if inventoryOnly {
      try FileManager.default.removeItem(
        at: fixture.directory.appendingPathComponent("compose.yaml"))
    }
    let project = inventoryOnly ? ["-p", "lifecycle"] : ["-f", "compose.yaml"]
    try fixture.succeeds(project + ["start", "--wait", "--wait-timeout", "2", "web"])
    #expect(
      try fixture.takeActions() == [
        "start lifecycle-db-1", "start lifecycle-cache-1", "start lifecycle-web-1",
      ])
    #expect(try fixture.containerIDs() == initial)
    #expect(try fixture.record("lifecycle-peer-1")["status"]["state"] == "stopped")
  }

  @Test(arguments: [false, true])
  func targetedStartWithARemovedDependency(_ wait: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    try fixture.succeeds(["rm", "--force", "db"])
    _ = try fixture.takeActions()
    let flags = wait ? ["--wait", "--wait-timeout", "2"] : []
    let result = try fixture.invoke(["-f", "compose.yaml", "start"] + flags + ["web"])
    #expect(result.status == (wait ? 1 : 0), Comment(rawValue: result.error))
    #expect(try fixture.takeActions() == ["start lifecycle-web-1"])
    #expect(try fixture.containerIDs() == ["lifecycle-web-1"])
  }

  @Test func targetedStartWithoutAReplicaUsesTheWholeProjectForTheEmptyCheck() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web: {image: 'alpine:web', network_mode: none}
        peer: {image: 'alpine:db', network_mode: none}
      """)
    let empty = try fixture.invoke(["-f", "compose.yaml", "start", "web"])
    #expect(empty.status != 0)
    try fixture.succeeds(["create", "peer"])
    _ = try fixture.takeActions()
    try fixture.succeeds(["-f", "compose.yaml", "start", "web"])
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs() == ["lifecycle-peer-1"])
    #expect(try fixture.record("lifecycle-peer-1")["status"]["state"] == "stopped")
  }

  @Test(arguments: [false, true])
  func targetedStartSkipsZeroReplicaConditionsAndStartsExistingScaleZeroReplicas(
    _ deploy: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    _ = try fixture.takeActions()
    let replicas = deploy ? "deploy: {replicas: 0}" : "scale: 0"
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, \(replicas)}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy}}
      """)
    try fixture.succeeds(["-f", "compose.yaml", "start", "--wait", "--wait-timeout", "2", "web"])
    let ids = deploy ? ["lifecycle-web-1"] : ["lifecycle-db-1", "lifecycle-web-1"]
    #expect(try fixture.takeActions() == ids.map { "start \($0)" })
    #expect(
      try fixture.record("lifecycle-db-1")["status"]["state"] == (deploy ? "stopped" : "running"))
  }

  @Test(arguments: ["deploy: {replicas: 0}", "scale: 0"])
  func targetedStartAllowsAnEmptyProjectAtZeroReplicas(_ replicas: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none, \(replicas)}
      """)
    try fixture.succeeds(["-f", "compose.yaml", "start", "--wait", "--wait-timeout", "2", "db"])
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs().isEmpty)
  }

  @Test(arguments: [false, true])
  func targetedStartDistinguishesInactiveFromUndefinedOptionalPrerequisites(
    _ defined: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    _ = try fixture.takeActions()
    let database = defined ? "  db: {image: 'alpine:db', network_mode: none, profiles: [data]}" : ""
    try fixture.writeProject(
      """
      services:
      \(database)
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy, required: false}}
      """)
    let result = try fixture.invoke(["-f", "compose.yaml", "start", "web"])
    #expect(result.status == (defined ? 0 : 1), Comment(rawValue: result.error))
    #expect(try fixture.takeActions() == (defined ? ["start lifecycle-web-1"] : []))
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
  }

  @Test(arguments: [false, true])
  func explicitRestartUsesOptInDependents(_ inventoryOnly: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_started, restart: true}}
        batch:
          image: alpine:web
          network_mode: none
          depends_on: [db]
      """)
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    if inventoryOnly {
      try FileManager.default.removeItem(
        at: fixture.directory.appendingPathComponent("compose.yaml"))
    }
    let project = inventoryOnly ? ["-p", "lifecycle"] : ["-f", "compose.yaml"]

    try fixture.succeeds(project + ["restart", "web"])
    #expect(try fixture.takeActions() == ["stop lifecycle-web-1", "start lifecycle-web-1"])

    try fixture.succeeds(project + ["restart", "--no-deps", "db"])
    #expect(try fixture.takeActions() == ["stop lifecycle-db-1", "start lifecycle-db-1"])

    try fixture.succeeds(project + ["restart", "db"])
    #expect(
      Set(try fixture.takeActions()) == [
        "stop lifecycle-db-1", "start lifecycle-db-1",
        "stop lifecycle-web-1", "start lifecycle-web-1",
      ])
  }

  @Test(arguments: [(false, false), (true, false), (true, true)])
  func explicitRestartChecksOnlyOptInConditionsBeforeStoppingADependent(
    _ restart: Bool, _ noDeps: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_healthy, restart: \(restart)}}
      """)
    let flags = noDeps ? ["--no-deps"] : []
    let result = try fixture.invoke(["-f", "compose.yaml", "restart"] + flags + ["db", "web"])
    #expect(result.status == (restart ? 1 : 0), Comment(rawValue: result.error))
    let actions = Set(try fixture.takeActions())
    let database: Set<String> = ["stop lifecycle-db-1", "start lifecycle-db-1"]
    let dependent: Set<String> = ["stop lifecycle-web-1", "start lifecycle-web-1"]
    #expect(actions == (restart ? database : database.union(dependent)))
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "running")
  }

  @Test(arguments: [["create"], ["up", "--no-start"]])
  func stagedRecreationPreservesTheDependentRestart(_ command: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_started, restart: true}}
        zpeer:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_started, restart: false}}
      """)
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try fixture.setDigest("sha256:" + String(repeating: "2", count: 64), for: "db")

    try fixture.succeeds(command)
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-zpeer-1")["status"]["state"] == "running")
    #expect(
      try fixture.takeActions() == [
        "stop lifecycle-web-1", "stop lifecycle-db-1", "delete lifecycle-db-1",
        "create lifecycle-db-1",
      ])

    try fixture.succeeds(["start"])
    #expect(try fixture.takeActions() == ["start lifecycle-db-1", "start lifecycle-web-1"])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func noDepsRestartsOnlyExplicitlySelectedDependents() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db: {image: 'alpine:db', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on: {db: {condition: service_started, restart: true}}
      """)
    try fixture.succeeds(["up", "-d", "web"])
    _ = try fixture.takeActions()
    try fixture.succeeds(["up", "-d", "--no-deps", "--force-recreate", "db"])
    #expect(try fixture.takeActions().filter { $0.hasSuffix("lifecycle-web-1") }.isEmpty)

    try fixture.setDigest("sha256:" + String(repeating: "2", count: 64), for: "db")
    try fixture.succeeds(["up", "-d", "--no-deps", "web", "db"])
    #expect(
      try fixture.takeActions().filter { $0.hasSuffix("lifecycle-web-1") } == [
        "stop lifecycle-web-1", "start lifecycle-web-1",
      ])
  }

  @Test func recreatesOnlyContainersWhoseImageChanged() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try fixture.setDigest("sha256:" + String(repeating: "2", count: 64), for: "web")
    try fixture.succeeds(["up", "-d", "--no-recreate"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d"])
    #expect(
      try fixture.takeActions() == [
        "stop lifecycle-web-1", "delete lifecycle-web-1", "create lifecycle-web-1",
        "start lifecycle-web-1",
      ])
  }

  @Test func createReconcilesTheDotenvPlatformWithoutChangingTheConfigHash() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, pull_policy: never}}")
    try fixture.putImages([("db", nil, nil)])
    let imageFile = fixture.directory.appendingPathComponent("images/db")
    var image = try Value.parseJSON(String(contentsOf: imageFile, encoding: .utf8))
    image["variants"] = .array(
      image["variants"].array + [
        ["platform": ["os": "linux", "architecture": "amd64"]]
      ])
    try image.json().write(to: imageFile, atomically: true, encoding: .utf8)
    let dotenv = fixture.directory.appendingPathComponent(".env")
    let create = ["create", "db"]
    let hash = ["config", "--hash=db"]

    try "CONTAINER_DEFAULT_PLATFORM=linux/arm64\n".write(
      to: dotenv, atomically: true, encoding: .utf8)
    let first = try fixture.invoke(hash)
    try #require(first.status == 0, Comment(rawValue: first.error))
    try fixture.succeeds(create)
    #expect(try fixture.takeActions() == ["create lifecycle-db-1"])

    try "CONTAINER_DEFAULT_PLATFORM=linux/amd64\n".write(
      to: dotenv, atomically: true, encoding: .utf8)
    let changed = try fixture.invoke(hash)
    try #require(changed.status == 0, Comment(rawValue: changed.error))
    #expect(changed.output == first.output)
    try fixture.succeeds(create)
    #expect(try fixture.takeActions() == ["delete lifecycle-db-1", "create lifecycle-db-1"])
    try fixture.succeeds(create)
    #expect(try fixture.takeActions().isEmpty)

    var record = try fixture.record("lifecycle-db-1")
    record["configuration"]["platform"] = ["os": "linux", "architecture": "arm64"]
    let recordFile = fixture.directory.appendingPathComponent("records/lifecycle-db-1.json")
    try record.json().write(to: recordFile, atomically: true, encoding: .utf8)
    try fixture.succeeds(["create", "--no-recreate", "db"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(create)
    #expect(try fixture.takeActions() == ["delete lifecycle-db-1", "create lifecycle-db-1"])
  }

  @Test(arguments: ["secrets", "configs"])
  func remountsAnAtomicallyReplacedFileSourceOnUp(_ kind: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let source = fixture.directory.appendingPathComponent("settings")
    try Data("original".utf8).write(to: source)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          \(kind): [{source: settings, uid: '0', gid: '0'}]
      \(kind):
        settings: {file: ./settings}
      """)
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])

    let handle = try FileHandle(forWritingTo: source)
    try handle.write(contentsOf: Data("inplace!".utf8))
    try handle.close()
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().isEmpty)

    try Data("replaced".utf8).write(to: source, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)
    try fixture.succeeds(["up", "-d", "--no-recreate"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["up", "-d"])
    #expect(
      try fixture.takeActions() == [
        "stop lifecycle-db-1", "delete lifecycle-db-1", "create lifecycle-db-1",
        "start lifecycle-db-1",
      ])
    try fixture.succeeds(["up", "-d"])
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func foreignNameCollisionAndDryRunLeaveRuntimeUntouched() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putForeignContainer(id: "lifecycle-web-1")
    let collision = try fixture.invoke(["up", "-d", "web"])
    #expect(collision.status != 0)
    #expect(collision.error.contains("lifecycle-web-1"))
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["--dry-run", "up", "-d", "db"])
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs() == ["lifecycle-web-1"])
  }

  @Test(arguments: [["create"], ["up", "-d"], ["up", "-d", "--no-recreate"], ["scale", "db=1"]])
  func convergenceRejectsALabelOnlyNameCollision(_ arguments: [String]) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let occupied = "lifecycle-db-1"
    let native = try fixture.putLabeledContainer(occupied, service: "db", state: "running")

    let result = try fixture.invoke(["-f", "compose.yaml"] + arguments)
    #expect(result.status != 0)
    #expect(result.error.contains(occupied))
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.record(occupied) == native)
  }

  @Test(arguments: [false, true])
  func convergenceLeavesUnownedReplicasAndOrphansAlone(_ noRecreate: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let nativeReplica = try fixture.putLabeledContainer(
      "native-db", service: "db", state: "running")
    let nativeOrphan = try fixture.putLabeledContainer(
      "native-orphan", service: "removed", state: "running")
    let flags = noRecreate ? ["--no-recreate"] : []

    try fixture.succeeds(["-f", "compose.yaml", "up", "-d", "--remove-orphans"] + flags + ["db"])
    #expect(try fixture.takeActions() == ["create lifecycle-db-1", "start lifecycle-db-1"])
    #expect(try fixture.record("native-db") == nativeReplica)
    #expect(try fixture.record("native-orphan") == nativeOrphan)
  }

  @Test(arguments: [("exited", "lifecycle"), ("running", "lifecycle"), ("exited", "foreign")])
  func runNameReuseRequiresAnEligibleOrphan(_ state: String, _ project: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let id = "named-task"
    let previous = try fixture.putLabeledContainer(
      id, service: "db", state: state,
      labels: [Label.hash: "fixture", Label.oneOff: "True", Label.project: .string(project)])
    let run = ["run", "--rm", "-T", "--no-deps", "--name", id]
    let collision = try fixture.invoke(run + ["db", "true"])
    #expect(collision.status == 1 && collision.error.contains("already in use"))
    #expect(try fixture.takeActions().isEmpty)

    let reuse = try fixture.invoke(run + ["--remove-orphans", "db", "true"])
    if state == "exited" && project == "lifecycle" {
      #expect(reuse.status == 37, Comment(rawValue: reuse.error))
      #expect(try fixture.takeActions() == ["delete named-task", "run named-task true"])
      #expect(try fixture.containerIDs().isEmpty)
    } else {
      #expect(reuse.status == 1 && reuse.error.contains("already in use"))
      #expect(try fixture.takeActions().isEmpty)
      #expect(try fixture.record(id) == previous)
    }
  }

  @Test func detachedAutoRemoveKeepsStagedFilesUntilExitAndAllowsNameReuse() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeDetachedRunProject()
    let id = "named-task"
    let arguments = ["run", "-d", "--rm", "--name", id, "db"]
    let first = try fixture.invoke(arguments)
    try #require(first.status == 0, Comment(rawValue: first.error))
    #expect(first.output == id + "\n")
    #expect(try fixture.record(id)["status"]["state"] == "running")
    #expect(try fixture.takeActions().contains("exec named-task mark-start"))
    #expect(Set(try fixture.stagedRunValues(id)) == ["settings-payload", "secret-payload"])
    let duplicate = try fixture.invoke(arguments)
    #expect(duplicate.status != 0 && duplicate.error.contains("already in use"))

    try fixture.releaseDetachedRun(id, code: 29)
    try fixture.waitForDetachedRemoval(id)
    let next = try fixture.invoke(arguments)
    try #require(next.status == 0, Comment(rawValue: next.error))
    #expect(next.output == id + "\n")
    #expect(Set(try fixture.stagedRunValues(id)) == ["settings-payload", "secret-payload"])
    try fixture.releaseDetachedRun(id, code: 0)
    try fixture.waitForDetachedRemoval(id)
  }

  @Test func detachedOneOffPostStartRunsWhileImageHealthMetadataIsBlocked() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareOneOffHealth(image: ["CMD", "one-off-probe"], healthcheck: "{}")
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {}
          post_start: [{command: [mark-start]}]
      """)
    let id = "post-start-one-off"
    let metadata = fixture.directory.appendingPathComponent("one-off-image-metadata-gate")
    try #require(mkfifo(metadata.path, 0o600) == 0)
    let run = try fixture.launch(["run", "-d", "--rm", "--name", id, "db"], capture: "detached-")
    defer {
      closeFixturePipe(metadata)
      if run.child.isRunning {
        _ = try? fixture.result(run, timeout: .seconds(5))
      }
      if (try? fixture.containerIDs().contains(id)) == true {
        try? fixture.releaseDetachedRun(id, code: 0)
        _ = try? fixture.waitForOneOff(id) { $0.isNull }
      }
    }
    try #require(
      fixture.waitForOutput(
        "one-off image metadata blocked\n", file: "actions", timeout: .seconds(5)))
    try #require(
      fixture.waitForOutput("exec \(id) mark-start\n", file: "actions", timeout: .seconds(3)))
    let metadataWriter = open(metadata.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    try #require(metadataWriter >= 0, "image metadata was no longer blocked when the hook ran")
    close(metadataWriter)
    let result = try fixture.result(run, timeout: .seconds(2))
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == id + "\n")

    try fixture.releaseDetachedRun(id, code: 0)
    let removed = try fixture.waitForOneOff(id) { $0.isNull }
    #expect(removed.isNull)
  }

  @Test(arguments: [true, false])
  func oneOffHealthFollowsTheRun(detached: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareOneOffHealth(
      image: ["CMD", "failing-probe"],
      healthcheck: "{test: [CMD, one-off-probe], interval: 100ms, timeout: 20s, retries: 1}")
    let id = "health-one-off"
    let gate = fixture.directory.appendingPathComponent("probe-gate")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let phase = fixture.directory.appendingPathComponent("one-off-probe-phase")
    try "initial".write(to: phase, atomically: true, encoding: .utf8)
    let arguments = ["run", "--rm", "--name", id, "db"]
    var attachment: LifecycleFixture.Invocation?
    defer {
      closeFixturePipe(gate)
      try? fixture.releaseDetachedRun(id, code: 0)
      if let attachment, attachment.child.isRunning {
        do {
          _ = try fixture.result(attachment, timeout: .seconds(5))
        } catch {
          Issue.record(error)
        }
      }
    }
    if detached {
      try fixture.succeeds(["run", "-d"] + arguments.dropFirst())
    } else {
      attachment = try fixture.launch(["run", "-T"] + arguments.dropFirst(), capture: "one-off-")
    }

    let pid = try fixture.checkOneOffHealthTransitions(id)
    try fixture.releaseDetachedRun(id, code: 29)
    if let attachment {
      let result = try fixture.result(attachment, timeout: .seconds(5))
      #expect(result.status == 29, Comment(rawValue: result.error))
    }
    let removed = try fixture.waitForOneOff(id) { $0.isNull }
    #expect(removed.isNull)
    let probeStatus = kill(pid, 0)
    let probeError = errno
    #expect(probeStatus == -1 && probeError == ESRCH, "one-off probe PID \(pid) is still alive")
    let launches = try fixture.takeActions().filter {
      $0 == "start \(id)" || $0.hasPrefix("run \(id) ")
    }
    #expect(launches.count == 1)
  }

  @Test(arguments: ["none", "local"], [false, true])
  func detachedRunHonorsLoggingDriver(_ driver: String, job: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["-p", "lifecycle", "down"]) }
    let section = job ? "jobs" : "services"
    let trigger = job ? "\n    triggers: {manual: true}" : ""
    try fixture.writeProject(
      """
      \(section):
        task:
          image: alpine:db
          network_mode: none
          logging: {driver: \(driver)}\(trigger)
      """)
    let payload = "detached run output\n"
    try Data(payload.utf8).write(to: fixture.directory.appendingPathComponent("logging-output"))
    let id = "detached-logging"
    let run = try fixture.invoke(
      ["run", "-d", "-T", "--interactive=false", "--name", id, "task"])
    try #require(run.status == 0, Comment(rawValue: run.error))
    #expect(run.output == id + "\n")
    #expect(!run.error.contains(payload))

    let finished = try fixture.invoke(["-p", "lifecycle", "wait", "task"])
    try #require(finished.status == 0, Comment(rawValue: finished.error))
    #expect(finished.output == "container \"\(id)\" exited with status code 0\n")
    let history = try fixture.invoke(["-p", "lifecycle", "logs", "--no-log-prefix", "task"])
    #expect(history.status == 0 && history.output.isEmpty && history.error.isEmpty)

    let retained = try fixture.managedOutputFiles().filter {
      $0.lastPathComponent == "output.jsonl"
    }
    if driver == "none" {
      #expect(retained.isEmpty)
    } else {
      let log = try #require(retained.first)
      let contents = try String(contentsOf: log, encoding: .utf8)
      let chunks = try contents.split(whereSeparator: \.isNewline).map {
        try JSONDecoder().decode(LogChunk.self, from: Data($0.utf8))
      }
      #expect(String(decoding: chunks.flatMap(\.bytes), as: UTF8.self) == payload)
    }
  }

  @Test(arguments: ["inherit", "disable", "none"])
  func oneOffHealthHonorsImageAndDisableSettings(_ mode: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let fields = ["inherit": "{}", "disable": "{disable: true}", "none": "{test: [NONE]}"]
    try fixture.prepareOneOffHealth(
      image: ["CMD-SHELL", "image-probe"], healthcheck: try #require(fields[mode]))
    let id = "health-one-off"
    defer { try? fixture.releaseDetachedRun(id, code: 0) }
    try fixture.succeeds(["run", "-d", "--name", id, "db"])

    let disabled = mode != "inherit"
    let row = try fixture.waitForOneOff(id) {
      disabled ? $0["State"] == "running" : $0["Health"] == "healthy"
    }
    try #require(row["State"] == "running")
    #expect(row["Health"] == .string(disabled ? "" : "healthy"))
    try fixture.releaseDetachedRun(id, code: 29)
    let result = try fixture.invoke(["wait", "db"])
    #expect(result.status == 29, Comment(rawValue: result.error))
    let exited = try fixture.waitForOneOff(id) { $0["State"] == "exited" }
    #expect(exited["ExitCode"] == 29 && exited["Health"] == "")
    let actions = try fixture.takeActions()
    #expect(actions.filter { $0 == "start \(id)" }.count == 1)
    let probes = Set(actions.filter { $0.hasPrefix("probe ") })
    #expect(probes == (disabled ? [] : ["probe /bin/ash -c image-probe"]))
  }

  @Test func oneOffHealthRejectsAReplacementWithTheSameName() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.prepareOneOffHealth(image: ["CMD-SHELL", "image-probe"], healthcheck: "{}")
    let id = "health-one-off"
    let record = fixture.directory.appendingPathComponent("records/\(id).json")
    defer { try? fixture.releaseDetachedRun(id, code: 0) }
    try fixture.succeeds(["run", "-d", "--name", id, "db"])
    let healthy = try fixture.waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(healthy["Health"] == "healthy")
    var replacement = try fixture.record(id)
    replacement["configuration"]["labels"][Label.runID] = .string(UUID().uuidString)
    try replacement.json().write(to: record, atomically: true, encoding: .utf8)
    let replacementRow = try fixture.waitForOneOff(id) { $0["Health"] == "" }
    #expect(replacementRow["State"] == "running" && replacementRow["Health"] == "")
    try fixture.releaseDetachedRun(id, code: 0)
    let exited = try fixture.waitForOneOff(id) { $0["State"] == "exited" }
    try #require(exited["State"] == "exited")
  }

  @Test func detachedFailureReportsStartupErrorAndRemovesStagedFiles() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeDetachedRunProject()
    try Data().write(to: fixture.directory.appendingPathComponent("reject-start"))
    let id = "failed-task"
    let result = try fixture.invoke(["run", "-d", "--rm", "--name", id, "db"])
    #expect(result.status == 29 && result.output.isEmpty)
    #expect(result.error.contains("guest could not start"))
    #expect(try fixture.containerIDs().isEmpty)
    #expect(try fixture.stagedRunValues(id).isEmpty)
  }

  @Test(arguments: [true, false], [true, false])
  func detachedOneOffUsesTheRequestedStreams(tty: Bool, input: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          tty: \(!tty)
          stdin_open: \(!input)
          configs: [settings]
      configs:
        settings: {content: fixture}
      """)
    try fixture.exitOnStart()
    try Data().write(to: fixture.directory.appendingPathComponent("trace-job-stdio"))

    var masterFD: Int32 = -1
    var slaveFD: Int32 = -1
    try #require(openpty(&masterFD, &slaveFD, nil, nil, nil) == 0)
    let master = FileHandle(fileDescriptor: masterFD, closeOnDealloc: true)
    let slave = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)

    let id = "one-off-streams"
    var flags = ["run", "-d", "--rm", "--name", id]
    if !tty { flags.append("-T") }
    if !input { flags.append("--interactive=false") }
    let invocation = try fixture.launch(
      flags + ["db"], input: input ? slave : .nullDevice, terminalOutput: slave)
    let result = try fixture.result(invocation, timeout: .seconds(8))
    try #require(result.status == 0, Comment(rawValue: result.error))
    try fixture.waitForDetachedRemoval(id)

    var output = pollfd(fd: master.fileDescriptor, events: Int16(POLLIN), revents: 0)
    try #require(poll(&output, 1, 500) == 1 && output.revents & Int16(POLLIN) != 0)
    let printed = String(decoding: master.availableData, as: UTF8.self)
    #expect(printed.trimmingCharacters(in: .whitespacesAndNewlines) == id)

    let actions = try fixture.takeActions()
    let create = try #require(
      actions.first { $0.hasPrefix("create-stdio \(id) ") }
        ?? actions.first { $0 == "create-stdio \(id)" })
    #expect(create.split(separator: " ").contains("--tty") == tty)
    let start = "start-stdio --attach" + (input ? " --interactive" : "") + " \(id)"
    #expect(actions.filter { $0.hasPrefix("start-stdio ") } == [start])
    let source = input ? (tty ? "terminal" : "pipe") : "closed"
    #expect(actions.filter { $0.hasPrefix("start-input ") } == ["start-input \(source)"])
  }

  @Test(arguments: [true, false])
  func attachDrainsDetachedRunAndReturnsItsStatus(remove: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      "services: {db: {image: 'alpine:db', network_mode: none, stdin_open: false, tty: true}}")
    let id = "detached-input"
    try Data().write(to: fixture.directory.appendingPathComponent("read-attached-input"))
    try fixture.succeeds(["run", "-d", "-T", "--name", id] + (remove ? ["--rm"] : []) + ["db"])
    defer { _ = try? fixture.invoke(["down", "--remove-orphans"]) }
    let input = Pipe()
    try input.fileHandleForWriting.write(contentsOf: Data("one\u{10}\u{11}two\n".utf8))
    if remove { try input.fileHandleForWriting.close() }
    let attachment = try fixture.launch(
      ["attach", "db"], capture: "live-", input: input.fileHandleForReading)
    if !remove {
      #expect(
        fixture.waitForOutput(
          "reply:one\u{10}\u{11}two\n", file: "live-output", timeout: .seconds(4)))
      try input.fileHandleForWriting.close()
    }
    let result = try fixture.result(attachment, timeout: .seconds(12))
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(result.output == "reply:one\u{10}\u{11}two\n")
    #expect(result.error == "final diagnostic\n")
    let row = try fixture.waitForOneOff(id) { remove ? $0.isNull : $0["ExitCode"] == 37 }
    #expect(remove ? row.isNull : row["ExitCode"] == 37)
  }

  @Test func attachWaitsForDetachedRunToPublishInputAndOutput() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject("services: {db: {image: 'alpine:db', network_mode: none}}")
    try fixture.prepareLogGate()
    let loggingGate = fixture.directory.appendingPathComponent("logging-gate")
    let observerGate = fixture.directory.appendingPathComponent("observer-release")
    let diagnostic = fixture.directory.appendingPathComponent("err-publication")
    try Data("final diagnostic\n".utf8).write(to: diagnostic)
    try #require(mkfifo(observerGate.path, 0o600) == 0)
    let id = "detached-publication"
    let run = try fixture.launch(["run", "-d", "-T", "--rm", "--name", id, "db"], capture: "run-")
    defer {
      closeFixturePipe(observerGate)
      try? FileManager.default.removeItem(at: observerGate)
      try? fixture.writeGate("finish", to: loggingGate)
      if run.child.isRunning { _ = try? fixture.result(run, timeout: .seconds(5)) }
      if let down = try? fixture.launch(["down", "--remove-orphans"], capture: "down-") {
        _ = try? fixture.result(down, timeout: .seconds(5))
      }
    }
    _ = try fixture.waitForAction(prefix: "observer waiting")
    try #require(try fixture.record(id)["status"]["state"] == "running")
    let runtimeFiles = try fixture.managedOutputFiles()
    try #require(!runtimeFiles.contains { $0.lastPathComponent == "observed.json" })

    let input = Pipe()
    try input.fileHandleForWriting.write(contentsOf: Data("publication input\n".utf8))
    try input.fileHandleForWriting.close()
    let attachment = try fixture.launch(
      ["attach", "--sig-proxy=false", "db"], capture: "attach-", input: input.fileHandleForReading)
    defer {
      if attachment.child.isRunning {
        kill(attachment.child.processIdentifier, SIGKILL)
        attachment.child.waitUntilExit()
      }
    }
    _ = try fixture.waitForAction(prefix: "inventory \(attachment.child.processIdentifier) started")
    try #require(
      attachment.finished.wait(timeout: .now() + .seconds(2)) == .timedOut,
      "attach exited before the detached run published its streams")
    try fixture.writeGate("go", to: observerGate)
    let started = try fixture.result(run, timeout: .seconds(5))
    try #require(started.status == 0, Comment(rawValue: started.error))

    try fixture.releaseLogGate("read-input")
    let actions = try fixture.waitForAction(prefix: "got input publication input")
    #expect(actions.contains("got input publication input"))
    try fixture.releaseLogGate(diagnostic.lastPathComponent)
    try fixture.releaseLogGate("finish:37")
    let result = try fixture.result(attachment, timeout: .seconds(8))
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(result.output == "after\n")
    #expect(result.error == "final diagnostic\n")
    let remaining = try fixture.waitForOneOff(id) { $0.isNull }
    #expect(remaining.isNull)
  }

  @Test func rejectsInteractiveRunWithExplicitTTYAndPipedInput() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let input = Pipe()
    try input.fileHandleForWriting.close()
    let invocation = try fixture.launch(
      ["run", "--tty", "--no-deps", "db"], input: input.fileHandleForReading)
    let result = try fixture.result(invocation, timeout: .seconds(8))
    #expect(result.status == 1)
    #expect(result.error.contains("cannot attach stdin to a TTY-enabled container"))
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test func detachedRetainedRunReportsGuestStatusEvenOnFastExit() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.exitOnStart()
    let id = "retained-task"
    let result = try fixture.invoke(["run", "-d", "--no-deps", "--name", id, "db"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == id + "\n")
    let waited = try fixture.invoke(["wait", "db"])
    #expect(waited.status == 37, Comment(rawValue: waited.error))
    #expect(waited.output.contains("exited with status code 37"))
    let listed = try fixture.invoke(["ps", "-a", "--format", "json", "db"])
    let row = try Value.parseJSON(listed.output)
    #expect(row["Name"] == .string(id) && row["ExitCode"] == 37)
    try fixture.succeeds(["down", "--remove-orphans"])
  }

  @Test func detachedCleanupPreservesAReplacementContainer() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeDetachedRunProject()
    let id = "replaced-task"
    try fixture.succeeds(["run", "-d", "--rm", "--name", id, "db"])
    try fixture.putForeignContainer(id: id)
    try fixture.releaseDetachedRun(id, code: 37)
    try fixture.waitForDetachedRemoval(id, expectingReplacement: true)
    #expect(try fixture.record(id)["configuration"]["labels"][Label.project] == "foreign")
    #expect(try fixture.record(id)["status"]["state"] == "running")
  }

  @Test(arguments: ["lock", "delete"])
  func detachedCleanupStopsObservingAfterPermanentFailure(_ failure: String) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeDetachedRunProject()
    let id = "failed-cleanup"
    try fixture.succeeds(["run", "-d", "--rm", "--name", id, "db"])
    if failure == "lock" {
      let lock = fixture.projectMutationLock
      try FileManager.default.removeItem(at: lock)
      try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
    } else {
      try Data().write(to: fixture.directory.appendingPathComponent("reject-detached-delete"))
    }
    try fixture.releaseDetachedRun(id, code: 0)

    let waited = try fixture.invoke(["wait", "db"])
    #expect(waited.status == 0, Comment(rawValue: waited.error))
    #expect(waited.output.contains("container \"\(id)\" stopped"))
    #expect(try fixture.containerIDs() == [id])
    #expect(Set(try fixture.stagedRunValues(id)) == ["settings-payload", "secret-payload"])
    let deletions = try fixture.takeActions().filter { $0 == "delete \(id)" }
    #expect(deletions.count == (failure == "lock" ? 0 : 1))
  }

  @Test func detachedCleanupRecoversFromUnavailableInventoryAndDelayedStop() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeDetachedRunProject()
    let id = "recovering-cleanup"
    try fixture.succeeds(["run", "-d", "--rm", "--name", id, "db"])
    let unavailable = fixture.directory.appendingPathComponent("runtime-down")
    try Data().write(to: unavailable)
    try Data().write(to: fixture.directory.appendingPathComponent("delay-detached-stop"))
    try fixture.releaseDetachedRun(id, code: 0)

    _ = try fixture.waitForAction(prefix: "detached inventory unavailable")
    try FileManager.default.removeItem(at: unavailable)
    let actions = try fixture.waitForAction(prefix: "detached runtime reports running")
    #expect(!actions.contains("delete \(id)"))
    #expect(Set(try fixture.stagedRunValues(id)) == ["settings-payload", "secret-payload"])
    try Data().write(to: fixture.directory.appendingPathComponent("finish-detached-stop"))
    try fixture.waitForDetachedRemoval(id)
    #expect(try fixture.takeActions().filter { $0 == "delete \(id)" }.count == 1)
  }

  @Test func oneOffPreservesGuestArgumentsAndStatus() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "run", "-T", "--no-deps", "--name", "one-off", "web", "echo", "--name", "guest",
    ])
    #expect(result.status == 37)
    #expect(try fixture.takeActions() == ["run one-off echo --name guest"])
    #expect(try fixture.containerIDs().isEmpty)
  }

  @Test func downRemovesSelectedProjectContainersInReverseDependencyOrder() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try fixture.putForeignContainer(id: "foreign-web-1")
    let invalid = try fixture.invoke(["down", "--rmi", "everything"])
    #expect(invalid.status != 0)
    #expect(invalid.error.contains("--rmi"))
    #expect(try fixture.takeActions().isEmpty)

    try fixture.succeeds(["down"])
    #expect(
      try fixture.takeActions() == [
        "stop lifecycle-web-1", "delete lifecycle-web-1", "stop lifecycle-db-1",
        "delete lifecycle-db-1",
      ])
    #expect(try fixture.containerIDs() == ["foreign-web-1"])
  }

  @Test(
    arguments: [
      ["start"], ["start", "db"], ["start", "--wait", "--wait-timeout", "2", "db"],
      ["restart"], ["restart", "db"], ["stop"], ["kill"],
      ["kill", "--remove-orphans"], ["rm", "--force"], ["rm", "--force", "--stop"], ["pause"],
    ], [false, true])
  func lifecycleChangesOnlyOwnedContainers(_ arguments: [String], _ labelsOnly: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let command = try #require(arguments.first)
    let stopped = command == "start" || arguments == ["rm", "--force"]
    try fixture.succeeds(stopped ? ["create", "db"] : ["up", "-d", "db"])
    _ = try fixture.takeActions()

    let neighbor = "lifecycle-db-1"
    let state = stopped ? "stopped" : "running"
    let native = try fixture.putLabeledContainer(
      "aa-native-db", service: "db", state: state,
      labels: [Label.dependencies: "absent:service_started:true"])
    let orphan = try fixture.putLabeledContainer("native-orphan", service: "removed", state: state)
    let foreign = try fixture.putLabeledContainer(
      "foreign-db", service: "db", state: state,
      labels: [Label.project: "foreign", Label.hash: "fixture"])
    let project = labelsOnly ? ["-p", "lifecycle"] : ["-f", "compose.yaml"]

    try fixture.succeeds(project + arguments)
    let expected =
      switch command {
      case "start": ["start \(neighbor)"]
      case "restart": ["stop \(neighbor)", "start \(neighbor)"]
      case "stop": ["stop \(neighbor)"]
      case "kill": ["kill KILL \(neighbor)"]
      case "rm": (stopped ? [] : ["stop \(neighbor)"]) + ["delete \(neighbor)"]
      default: ["guest check \(neighbor)", "kill STOP \(neighbor)", "guest freeze \(neighbor)"]
      }
    #expect(try fixture.takeActions() == expected)
    #expect(try fixture.record("aa-native-db") == native)
    #expect(try fixture.record("native-orphan") == orphan)
    #expect(try fixture.record("foreign-db") == foreign)
  }

  @Test(arguments: [["down"], ["down", "--remove-orphans"], ["down", "db"]], [false, true])
  func downPreservesLabelOnlyContainersAndRemovesRetainedHooks(
    _ arguments: [String], _ labelsOnly: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "db"])
    _ = try fixture.takeActions()

    let native = try fixture.putLabeledContainer("native-db", service: "db", state: "running")
    let orphan = try fixture.putLabeledContainer(
      "native-orphan", service: "removed", state: "running")
    let hook: Object = ["com.docker.compose.hook": "pre_start", Label.oneOff: "True"]
    _ = try fixture.putLabeledContainer(
      "retained-hook", service: "db", state: "stopped", labels: hook)
    var hashedHook = hook
    hashedHook[Label.hash] = "fixture"
    _ = try fixture.putLabeledContainer(
      "hashed-hook", service: "db", state: "stopped", labels: hashedHook)
    let foreignHook = try fixture.putLabeledContainer(
      "foreign-hook", service: "db", state: "stopped",
      labels: hook.merging([Label.project: "foreign"]) { _, other in other })
    let project = labelsOnly ? ["-p", "lifecycle"] : ["-f", "compose.yaml"]

    let ps = try fixture.invoke(project + ["ps", "--all", "--quiet"])
    #expect(ps.status == 0 && ps.output == "lifecycle-db-1\n", Comment(rawValue: ps.error))
    try fixture.succeeds(project + ["top", "db"])
    #expect(try fixture.takeActions() == ["top lifecycle-db-1"])

    try fixture.succeeds(project + arguments)
    #expect(
      try fixture.takeActions().sorted() == [
        "delete hashed-hook", "delete lifecycle-db-1", "delete retained-hook",
        "stop lifecycle-db-1",
      ])
    #expect(try fixture.containerIDs() == ["foreign-hook", "native-db", "native-orphan"])
    #expect(try fixture.record("native-db") == native)
    #expect(try fixture.record("native-orphan") == orphan)
    #expect(try fixture.record("foreign-hook") == foreignHook)
  }

  @Test func downPrunesOnlySelectedImagesAndKeepsOtherOwnersAndProfiles() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web: {image: 'alpine:web', network_mode: none}
        db: {image: 'alpine:db', network_mode: none}
        tools: {image: 'alpine:tools', profiles: [tools]}
      """)
    try fixture.putImages([
      ("web", "lifecycle", "web"), ("db", "lifecycle", "db"),
      ("tool", "lifecycle", "tools"), ("other", "foreign", "web"),
      ("orphan", "lifecycle", "removed"), ("base", nil, nil),
    ])
    try fixture.succeeds(["--dry-run", "down", "--rmi", "local", "web"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["down", "--rmi", "local", "web"])
    #expect(try fixture.takeActions() == ["image delete alpine:web"])
    try fixture.succeeds(["down", "--rmi=local", "--remove-orphans"])
    #expect(try fixture.takeActions() == ["image delete alpine:db", "image delete alpine:orphan"])
    try fixture.succeeds(["down", "--rmi", "local", "--remove-orphans"])
    #expect(try fixture.takeActions().isEmpty)
  }

  @Test(arguments: [false, true])
  func downRemovesOnlyFinishedOrphansAndSelectedOneOffs(_ scoped: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let owned: Object = [Label.hash: "fixture"]
    let run: Object = [Label.hash: "fixture", Label.oneOff: "True"]
    for (name, service, state) in [
      ("selected", "web", "running"), ("unselected", "db", "running"),
      ("finished", "db", "exited"), ("live", "removed", "running"),
      ("created", "removed", "stopped"), ("dead", "removed", "dead"),
    ] {
      _ = try fixture.putLabeledContainer(name, service: service, state: state, labels: run)
    }
    _ = try fixture.putLabeledContainer(
      "orphan", service: "removed", state: "running", labels: owned)
    try fixture.succeeds(["down", "--remove-orphans"] + (scoped ? ["web"] : []))
    let expected = ["created", "live"] + (scoped ? ["unselected"] : [])
    #expect(try fixture.containerIDs() == expected)
  }

  @Test func downContinuesAfterARetainedHookFailsAndKeepsItsVolume() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    var initRuns: [String: String] = [:]
    for name in ["failed", "removed"] {
      let runID = UUID().uuidString.lowercased()
      let volume = name + "-data"
      initRuns[volume] = runID
      _ = try fixture.putLabeledContainer(
        name, service: "former", state: "stopped",
        labels: [Label.hook: "pre_start", Label.oneOff: "True", Label.runID: .string(runID)],
        volume: volume)
    }
    try fixture.putAnonymousVolumes(["failed-data", "removed-data"], initRuns: initRuns)
    try Data("keep".utf8).write(to: fixture.directory.appendingPathComponent("delete-failed.race"))
    let result = try fixture.invoke(["down"])
    #expect(result.status == 0 && result.error.contains("failed"), Comment(rawValue: result.error))
    #expect(try fixture.containerIDs() == ["failed"])
    #expect(
      try fixture.takeActions() == [
        "delete failed", "delete removed", "volume delete removed-data",
      ])
  }

  @Test(arguments: [(false, false), (true, false), (false, true)])
  func downOnlyRemovesInheritedInitVolumesWhenRequested(_ volumes: Bool, _ replicaRemoved: Bool)
    throws
  {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    if !replicaRemoved {
      _ = try fixture.putLabeledContainer(
        "lifecycle-db-1", service: "db", state: "stopped", labels: [Label.hash: "fixture"],
        volume: "replica-data")
    }
    let runID = UUID().uuidString.lowercased()
    let id = "cc-init-" + runID
    var hook = try fixture.putLabeledContainer(
      id, service: "db", state: "stopped",
      labels: [Label.hook: "pre_start", Label.oneOff: "True", Label.runID: .string(runID)])
    hook["configuration"]["mounts"] = .array(
      ["init-data", "replica-data"].map {
        ["type": ["volume": ["name": .string($0)]]]
      })
    try Data(hook.json().utf8).write(
      to: fixture.directory.appendingPathComponent("records/\(id).json"), options: .atomic)
    try fixture.putAnonymousVolumes(["init-data", "replica-data"], initRuns: ["init-data": runID])

    try fixture.succeeds(["down"] + (volumes ? ["--volumes"] : []))
    #expect(try fixture.containerIDs().isEmpty)
    #expect(
      try fixture.takeActions().filter { $0.hasPrefix("volume delete ") }
        == ["volume delete init-data"] + (volumes ? ["volume delete replica-data"] : []))
  }

  @Test func inventoryDownPrunesAnOrphanImageOnlyWhenRequested() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImages([("orphan", "lifecycle", "removed")])

    try fixture.succeeds(["-p", "lifecycle", "down", "--rmi", "local"])
    #expect(try fixture.takeActions().isEmpty)
    try fixture.succeeds(["-p", "lifecycle", "down", "--rmi", "local", "--remove-orphans"])
    #expect(try fixture.takeActions() == ["image delete alpine:orphan"])
  }

  @Test func scopedDownPrunesOrphanImagesWithoutPruningUnselectedImages() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImages([
      ("web", "lifecycle", "web"), ("db", "lifecycle", "db"), ("orphan", "lifecycle", "removed"),
    ])

    try fixture.succeeds(["down", "--rmi", "local", "--remove-orphans", "web"])
    #expect(try fixture.takeActions() == ["image delete alpine:orphan", "image delete alpine:web"])
  }

  @Test func orphanCleanupPreservesAnOrphanOnlyAnonymousVolume() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putAnonymousVolumes(["replica-data", "orphan-data"])
    for (id, service, volume) in [
      ("web-1", "web", "replica-data"), ("removed-1", "removed", "orphan-data"),
    ] {
      _ = try fixture.putLabeledContainer(
        id, service: service, state: "stopped", labels: [Label.hash: "fixture"], volume: volume)
    }

    try fixture.succeeds(["down", "--volumes", "--remove-orphans"])
    #expect(try fixture.containerIDs().isEmpty)
    #expect(
      try fixture.takeActions().filter { $0.hasPrefix("volume delete") } == [
        "volume delete replica-data"
      ])
  }

  @Test func downAllPrunesNamedImagesButKeepsImagesReferencedByStoppedContainers() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImages([("web", nil, nil), ("db", nil, nil), ("unused", nil, nil)])
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    try """
    {"id":"foreign","configuration":{"image":{"reference":"alpine:db"}},"status":{"state":"stopped"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/foreign.json"), atomically: true,
      encoding: .utf8)
    try fixture.succeeds(["down", "--rmi", "local"])
    #expect(try fixture.takeActions().allSatisfy { !$0.hasPrefix("image delete") })
    try fixture.succeeds(["down", "--rmi", "all"])
    #expect(try fixture.takeActions() == ["image delete alpine:web"])
  }

  @Test func downRejectsAnUnreadableImageListBeforeStoppingServices() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d"])
    _ = try fixture.takeActions()
    let result = try fixture.invoke(["down", "--rmi", "local"])
    #expect(result.status != 0)
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs().count == 2)
  }

  @Test func scopedDownRemovesOnlyExclusiveNamedVolumes() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          volumes: [own:/own, shared:/shared, protected:/protected, outside:/external, busy:/busy]
        db: {image: 'alpine:db', volumes: ['shared:/shared']}
        later: {image: 'alpine:db', profiles: [dev], volumes: ['protected:/protected']}
      volumes:
        own: {}
        shared: {}
        protected: {}
        outside: {external: true, name: lifecycle_outside}
        busy: {}
      """)
    let volumes = ["own", "shared", "protected", "outside", "busy", "stale"].map { key -> Value in
      [
        "id": .string("lifecycle_" + key),
        "configuration": ["labels": [Label.project: "lifecycle", Label.volume: .string(key)]],
      ]
    }
    try Value.array(volumes).json().write(
      to: fixture.directory.appendingPathComponent("volumes.json"), atomically: true,
      encoding: .utf8)
    try """
    {"id":"foreign","configuration":{"mounts":[{"type":{"volume":{"name":"lifecycle_busy"}}}]},"status":{"state":"stopped"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/foreign.json"), atomically: true,
      encoding: .utf8)
    try fixture.succeeds(["down", "-v", "web"])
    #expect(try fixture.takeActions() == ["volume delete lifecycle_own"])
  }

  @Test(arguments: [false, true])
  func scopedDownRemovesIdleNetworksInTheLoadedModel(_ allResources: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        web:
          image: alpine:web
          depends_on: [db]
          networks: [shared, busy, outside, renamed, foreign]
        db: {image: 'alpine:db', networks: [dependency]}
        worker: {image: 'alpine:db', networks: [shared, worker]}
        later: {image: 'alpine:db', profiles: [dev], networks: [shared, disabled]}
      networks:
        shared: {}
        busy: {}
        outside: {external: true, name: lifecycle_outside}
        renamed: {name: current-name}
        foreign: {}
        dependency: {}
        worker: {}
        disabled: {}
        unused: {}
      """)
    let owned = [
      "shared", "busy", "outside", "renamed", "dependency", "worker", "disabled",
      "unused", "stale",
    ].map { (id: "lifecycle_" + $0, key: Optional($0), project: "lifecycle") }
    try fixture.putTeardownResources(
      "network", owned + [(id: "lifecycle_foreign", key: "foreign", project: "foreign")])
    try """
    {"id":"neighbor","configuration":{"networks":[{"network":"lifecycle_busy"}]},"status":{"state":"stopped"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/neighbor.json"), atomically: true,
      encoding: .utf8)

    let options = allResources ? ["--all-resources"] : []
    try fixture.succeeds(options + ["-f", "compose.yaml", "down", "web"])
    let removable =
      ["dependency", "shared"] + (allResources ? ["disabled", "unused", "worker"] : [])
    #expect(
      try fixture.takeActions().sorted()
        == removable.sorted().map { "network delete lifecycle_\($0)" })
    #expect(try fixture.containerIDs() == ["neighbor"])
  }

  @Test(arguments: [false, true])
  func scopedInventoryDownRecoversResourcesAfterPartialTeardown(_ volumes: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    _ = try fixture.putLabeledContainer(
      "lifecycle-web-1", service: "web", state: "stopped", labels: [Label.hash: "fixture"])
    let resources: [(id: String, key: String?, project: String)] = [
      ("idle", "idle", "lifecycle"), ("busy", "busy", "lifecycle"),
      ("foreign", "foreign", "other"), ("unlabeled", nil, "lifecycle"),
    ]
    try fixture.putTeardownResources("network", resources)
    try fixture.putTeardownResources("volume", resources)
    try """
    {"id":"neighbor","configuration":{"networks":[{"network":"busy"}],"mounts":[{"type":{"volume":{"name":"busy"}}}]},"status":{"state":"stopped"}}
    """.write(
      to: fixture.directory.appendingPathComponent("records/neighbor.json"), atomically: true,
      encoding: .utf8)

    let command = ["-p", "lifecycle", "down"] + (volumes ? ["--volumes"] : [])
    try fixture.succeeds(command + ["web"])
    let expected =
      ["delete lifecycle-web-1", "network delete idle"] + (volumes ? ["volume delete idle"] : [])
    #expect(try fixture.takeActions().sorted() == expected)
    #expect(try fixture.containerIDs() == ["neighbor"])

    try fixture.succeeds(command + ["web"])
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs() == ["neighbor"])
  }

  @Test func repeatedInventoryOnlyDownDoesNotBroadenAnEmptySelection() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "db"])
    _ = try fixture.takeActions()
    try fixture.succeeds(["-p", "lifecycle", "down", "web", "--remove-orphans", "-v"])
    #expect(try fixture.takeActions().isEmpty)
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
  }

  @Test(arguments: [
    ("interrupt", Int32(130)), ("terminate", 130), ("--exit-code-from", 37),
    ("--abort-on-container-exit", 0), ("--abort-on-container-failure", 37),
  ])
  func foregroundShutdownDuringDependencyStartup(_ trigger: String, status: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.putImageHealthcheck(["CMD", "failing-probe"])
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          stop_grace_period: 1s
          healthcheck: {start_period: 5m, interval: 1s}
        sibling: {image: 'alpine:web', network_mode: none}
        unrelated: {image: 'alpine:web', network_mode: none}
        web:
          image: alpine:web
          network_mode: none
          depends_on:
            db: {condition: service_healthy, required: false}
      """)
    try fixture.succeeds(["up", "-d", "unrelated"])
    try fixture.succeeds(["create", "web"])
    try Data().write(to: fixture.directory.appendingPathComponent("release-db-from-web"))

    var arguments = ["--progress", "plain", "up", "--no-attach", "db"]
    let signal: Int32?
    switch trigger {
    case "interrupt": signal = SIGINT
    case "terminate": signal = SIGTERM
    default:
      signal = nil
      arguments.append(trigger)
      if trigger == "--exit-code-from" { arguments.append("sibling") }
      arguments.append("sibling")
    }
    arguments.append("web")
    let up = try fixture.launch(arguments)
    defer {
      if up.child.isRunning {
        kill(up.child.processIdentifier, SIGKILL)
        up.child.waitUntilExit()
      }
      try? fixture.succeeds(["down"])
    }
    try #require(
      fixture.waitForOutput(
        "Container lifecycle-db-1 Waiting", file: "diagnostics", timeout: .seconds(8)))
    if let signal {
      try #require(kill(up.child.processIdentifier, signal) == 0)
    } else {
      let path = fixture.directory.appendingPathComponent(
        "records/lifecycle-sibling-1.json.release")
      let fd = open(path.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
      try #require(fd >= 0)
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try handle.write(contentsOf: Data("\(status)\n".utf8))
      try handle.close()
    }

    let result = try fixture.result(up, timeout: .seconds(8))
    #expect(result.status == status, Comment(rawValue: result.error))
    let actions = try fixture.takeActions()
    #expect(!actions.contains("start lifecycle-web-1"))
    #expect(actions.filter { $0.hasPrefix("kill ") } == ["kill TERM lifecycle-db-1"])
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
    #expect(try fixture.record("lifecycle-unrelated-1")["status"]["state"] == "running")
  }

  @Test(arguments: [
    ("start", SIGINT), ("start", SIGTERM), ("probe", SIGINT),
    ("post_start", SIGINT), ("post_start_wait", SIGTERM),
  ])
  func foregroundInterruptionReleasesNativeWorkers(_ phase: String, _ signal: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let probing = phase == "probe"
    let postStart = phase.hasPrefix("post_start")
    if probing {
      try fixture.putImageHealthcheck(["CMD", "shutdown-probe"])
    } else if !postStart {
      try Data().write(to: fixture.directory.appendingPathComponent("hold-native-start"))
    }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          stop_grace_period: 1s
          \(probing ? "healthcheck: {interval: 100ms, timeout: 1m}" : "")
          \(postStart ? "post_start: [{command: [shutdown-hook]}]" : "")
        unrelated: {image: 'alpine:web', network_mode: none}
      """)
    try fixture.succeeds(["up", "-d", "unrelated"])

    try verifyNativeWorkers(
      fixture, phase == "post_start_wait" ? ["up", "--wait", "db"] : ["up", "db"],
      signal: signal, exitCode: 130,
      whileRunning: {
        try #require(
          try fixture.record("lifecycle-db-1")["status"]["state"].string
            == (phase == "start" ? "stopped" : "running"))
      },
      afterExit: { () throws -> Void in
        #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
        #expect(try fixture.record("lifecycle-unrelated-1")["status"]["state"] == "running")
        if postStart {
          let signals = try fixture.takeActions().filter { $0.hasPrefix("kill ") }
          #expect(signals == ["kill TERM lifecycle-db-1"])
        }
      })
  }

  @Test(arguments: [
    ("run", nil as Int32?, Int32(0)), ("run", nil, 23), ("run", SIGINT, 130),
    ("run", SIGTERM, 143), ("pre_start", nil, 0), ("pre_start", nil, 23),
    ("pre_start", SIGTERM, 130),
  ])
  func autoRemovingCLIReleasesNativeWorkers(
    _ phase: String, _ signal: Int32?, _ exitCode: Int32
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let preStart = phase == "pre_start"
    let config =
      preStart
      ? ["    pre_start:", "      - command: [wait-for-shutdown]", "        configs: [settings]"]
      : ["    configs: [settings]"]
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
      \(config.joined(separator: "\n"))
      configs:
        settings: {content: settings-payload}
      """)
    let replica = "lifecycle-db-1"
    defer {
      if preStart && exitCode == 0 { try? fixture.succeeds(["down"]) }
    }
    let arguments =
      preStart
      ? ["up", signal == nil ? "-d" : "--no-attach", "db"]
      : ["run", "--rm", "-T", "--name", "cleanup", "db", "wait-for-shutdown"]
    var workerID = "cleanup"
    try verifyNativeWorkers(
      fixture, arguments, signal: signal, exitCode: exitCode,
      leavingDescendants: preStart,
      whileRunning: {
        if preStart {
          let ids = try fixture.containerIDs()
          workerID = try #require(ids.first { $0 != replica })
        }
        try #require(try fixture.record(workerID)["status"]["state"] == "running")
        try #require(try fixture.stagedRunValues(workerID) == ["settings-payload"])
      },
      afterExit: { () throws -> Void in
        #expect(try fixture.containerIDs() == (preStart ? [replica] : []))
        #expect(try fixture.stagedRunValues(workerID).isEmpty)
        if preStart {
          let started = exitCode == 0
          #expect(
            try fixture.record(replica)["status"]["state"]
              == .string(started ? "running" : "stopped"))
          #expect(try fixture.takeActions().contains("start \(replica)") == started)
        }
      })
  }

  @Test func interruptReleasesInitWorkersWhileStdoutIsBackpressured() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start: [{command: [wait-for-shutdown]}]
      """)
    try verifyNativeWorkers(
      fixture, ["up", "--no-attach", "db"], signal: SIGTERM, exitCode: 130, blockOutput: true,
      whileRunning: {},
      afterExit: { () throws -> Void in
        #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
        #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
      })
  }

  @Test(arguments: [("inventory", SIGTERM), ("hook", SIGINT)])
  func attachedRunInterruptReleasesStartupWorkers(_ phase: String, _ signal: Int32) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          healthcheck: {disable: true}
          post_start: [{command: [shutdown-hook]}]
      """)
    try verifyNativeWorkers(
      fixture, ["run", "--rm", "-T", "--name", "cleanup", "db", "block-\(phase)"],
      signal: signal, exitCode: 128 + signal,
      whileRunning: {
        try #require(try fixture.record("cleanup")["status"]["state"] == "running")
        try #require(try fixture.takeActions().contains("blocking \(phase)"))
      },
      afterExit: { () throws -> Void in
        #expect(try fixture.containerIDs().isEmpty)
      })
  }

  @Test(arguments: [(SIGTERM, false), (SIGINT, true)])
  func detachedInitInterruptReleasesUnresponsiveNativeWorkers(
    _ signal: Int32, _ replace: Bool
  ) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start:
            - command: [wait-for-shutdown]
              configs: [settings]
      configs:
        settings: {content: settings-payload}
      """)
    let replica = "lifecycle-db-1"
    var runner = ""
    var replacement: Value?
    try verifyNativeWorkers(
      fixture, ["up", "-d", "db"], signal: signal, exitCode: 128 + signal,
      ignoringSignals: true,
      whileRunning: {
        try #require(try fixture.record(replica)["status"]["state"] == "stopped")
        runner = try #require(try fixture.containerIDs().first { $0 != replica })
        try #require(try fixture.stagedRunValues(runner) == ["settings-payload"])
        var foreign = try fixture.record(runner)
        foreign["configuration"]["labels"] = [Label.project: "foreign"]
        foreign["status"] = ["state": "running"]
        let event = replace ? "replace-after-list" : "replace-on-delete"
        if replace { replacement = foreign }
        let path = fixture.directory.appendingPathComponent("records/\(runner).json.\(event)")
        try foreign.json().write(to: path, atomically: true, encoding: .utf8)
      },
      afterExit: { () throws -> Void in
        let current = try fixture.record(runner)
        if let replacement {
          #expect(current == replacement)
          #expect(try fixture.stagedRunValues(runner).isEmpty)
        } else {
          #expect(current["configuration"]["labels"][Label.project] == "lifecycle")
          #expect(try fixture.stagedRunValues(runner) == ["settings-payload"])
        }
        let actions = try fixture.takeActions()
        #expect(!actions.contains("delete \(runner)"))
        #expect(!actions.contains("start lifecycle-db-1"))
      })
  }

  @Test(arguments: [false, true])
  func initCancellationBeforeLaunchDiscardsStagedResources(_ detached: Bool) throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let volumes = fixture.directory.appendingPathComponent("scheduled-volumes")
    try manager.createDirectory(at: volumes, withIntermediateDirectories: false)
    let gate = fixture.directory.appendingPathComponent("init-volume-create-gate")
    try #require(mkfifo(gate.path, 0o600) == 0)
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start:
            - command: [read-mounted-files]
              configs: [settings]
              volumes:
                - type: volume
                  target: /init-data
                  volume: {nocopy: true}
      configs:
        settings: {content: settings-payload}
      """)
    let up = try fixture.launch(
      ["--progress", "plain", "up", detached ? "-d" : "--no-attach", "db"],
      environment: ["TMPDIR": fixture.directory.path])
    defer {
      try? fixture.writeGate("release", to: gate)
      if up.child.isRunning { _ = try? fixture.result(up, timeout: .seconds(8)) }
    }
    try #require(
      fixture.waitForOutput("init volume created", file: "actions", timeout: .seconds(8)))
    let names = try fixture.scheduledVolumeIDs()
    try #require(names.count == 1)
    let volume = try #require(names.first)
    let resource = try Value.parseJSON(
      String(contentsOf: volumes.appendingPathComponent(volume), encoding: .utf8))
    let runID = try #require(resource["configuration"]["labels"][Label.runID].string)
    let runner = "cc-init-" + runID
    try #require(kill(up.child.processIdentifier, SIGTERM) == 0)
    if !detached {
      try #require(
        fixture.waitForOutput("Gracefully Stopping...", file: "diagnostics", timeout: .seconds(4)))
    }
    try fixture.writeGate("release", to: gate)

    let result = try fixture.result(up, timeout: .seconds(8))
    #expect(up.child.terminationReason == .exit)
    #expect(result.status == (detached ? 143 : 130), Comment(rawValue: result.error))
    #expect(try fixture.containerIDs() == ["lifecycle-db-1"])
    #expect(try fixture.record("lifecycle-db-1")["status"]["state"] == "stopped")
    #expect(try fixture.scheduledVolumeIDs().isEmpty)
    let actions = try fixture.takeActions()
    #expect(actions.contains("volume delete \(volume)"))
    #expect(!actions.contains("init alpine:db read-mounted-files"))
    #expect(!actions.contains("start lifecycle-db-1"))
    let files = fixture.directory.appendingPathComponent(
      "Library/Application Support/container-compose/files/\(digest("lifecycle"))/\(digest(runner))"
    )
    #expect(!manager.fileExists(atPath: files.path))
    #expect(
      try manager.contentsOfDirectory(atPath: fixture.directory.path)
        .allSatisfy { !$0.hasPrefix("compose-init-") })
  }

  @Test func initCancellationAfterPublicationBeforeAcknowledgementWaitsForRemoval() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start:
            - command: [wait-before-cidfile]
              configs: [settings]
      configs:
        settings: {content: initial-value}
      """)
    let replica = "lifecycle-db-1"
    var runner = ""
    var cidfile = ""
    try verifyNativeWorkers(
      fixture, ["up", "-d", "db"], signal: SIGTERM, exitCode: 143,
      whileRunning: {
        runner = try #require(try fixture.containerIDs().first { $0.hasPrefix("cc-init-") })
        try #require(try fixture.record(replica)["status"]["state"] == "stopped")
        try #require(try fixture.record(runner)["status"]["state"] == "stopped")
        try #require(try fixture.stagedRunValues(runner) == ["initial-value"])
        cidfile = try String(
          contentsOf: fixture.directory.appendingPathComponent("init-cidfile"), encoding: .utf8)
        try #require(!FileManager.default.fileExists(atPath: cidfile))
      },
      afterExit: { () throws -> Void in
        #expect(try fixture.containerIDs() == [replica])
        #expect(try fixture.stagedRunValues(runner).isEmpty)
        #expect(
          !FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: cidfile).deletingLastPathComponent().path))
        let actions = try fixture.takeActions()
        #expect(actions.contains("init config available"))
        #expect(!actions.contains("delete \(runner)"))
        #expect(!actions.contains("start \(replica)"))
      })
  }

  @Test func initRetainsMountedConfigUntilDelayedCreateIsResolved() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          pre_start:
            - command: [delay-publication]
              configs: [settings]
      configs:
        settings: {content: settings-payload}
      """)
    let result = try fixture.invoke(["up", "-d", "db"])
    #expect(result.status == 44, Comment(rawValue: result.error))
    #expect(result.error.contains("services.db.pre_start[0] launcher exited with status 44"))
    let runner = try #require(try fixture.containerIDs().first { $0.hasPrefix("cc-init-") })
    #expect(try fixture.record(runner)["status"]["state"] == "stopped")
    #expect(try fixture.stagedRunValues(runner) == ["settings-payload"])
    let actions = try fixture.takeActions()
    #expect(!actions.contains("delete \(runner)"))
    #expect(!actions.contains("start lifecycle-db-1"))
  }

  private func verifyNativeWorkers(
    _ fixture: LifecycleFixture, _ arguments: [String], signal: Int32?, exitCode: Int32,
    ignoringSignals: Bool = false, blockOutput: Bool = false, leavingDescendants: Bool = false,
    whileRunning: () throws -> Void, afterExit: () throws -> Void
  ) throws {
    let peerInput = Pipe()
    let peer = Process()
    peer.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    peer.arguments = ["-e", "scalar <STDIN>"]
    peer.standardInput = peerInput
    peer.standardOutput = FileHandle.nullDevice
    try peer.run()
    defer {
      try? peerInput.fileHandleForWriting.close()
      if peer.isRunning { kill(peer.processIdentifier, SIGKILL) }
      peer.waitUntilExit()
    }

    let (gate, descendantLease) = try fixture.prepareShutdownGate(
      ignoringSignals: ignoringSignals, blockOutput: blockOutput,
      leavingDescendants: leavingDescendants)
    var owned: [pid_t] = []
    func workersExited() -> Bool {
      let deadline = DispatchTime.now() + .seconds(2)
      let poll = DispatchSemaphore(value: 0)
      repeat {
        if owned.allSatisfy({ kill($0, 0) == -1 && errno == ESRCH }) { return true }
        _ = poll.wait(timeout: .now() + .milliseconds(20))
      } while DispatchTime.now() < deadline
      return false
    }
    defer {
      try? gate.write(contentsOf: Data("teardown\n".utf8))
      try? descendantLease?.close()
      #expect(workersExited(), "Fixture workers survived teardown: \(owned)")
      try? gate.close()
    }
    let scratch = fixture.directory.appendingPathComponent("worker-tmp")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    let cleanupDeadline = ContinuousClock.now + .seconds(24)
    let output = blockOutput ? Pipe() : nil
    defer {
      try? output?.fileHandleForReading.close()
      try? output?.fileHandleForWriting.close()
    }
    let invocation = try fixture.launch(
      ["--progress", "plain"] + arguments, environment: ["TMPDIR": scratch.path],
      terminalOutput: output?.fileHandleForWriting)
    try output?.fileHandleForWriting.close()
    defer {
      if invocation.child.isRunning {
        kill(invocation.child.processIdentifier, SIGKILL)
        invocation.child.waitUntilExit()
      }
    }
    try #require(
      fixture.waitForOutput("\n", file: "shutdown-ready", timeout: .seconds(15)),
      Comment(rawValue: (try? String(contentsOf: invocation.diagnostics, encoding: .utf8)) ?? ""))
    let ready = try String(
      contentsOf: fixture.directory.appendingPathComponent("shutdown-ready"), encoding: .utf8)
    let fields = ready.split(whereSeparator: \.isWhitespace)
    let port = try #require(fields.first.flatMap { UInt16($0) })
    let workers = fields.dropFirst().compactMap { pid_t($0) }
    let expectedWorkers = leavingDescendants ? 3 : 2
    try #require(port > 0 && fields.count == expectedWorkers + 1)
    try #require(Set(workers).count == expectedWorkers)
    try #require(workers.allSatisfy { $0 > 1 })
    owned = workers
    try #require(owned.allSatisfy { kill($0, 0) == 0 })
    if leavingDescendants {
      let group = getpgid(owned[0])
      try #require(group > 0 && owned.allSatisfy { getpgid($0) == group })
    }
    try #require(peer.isRunning)

    let socketFD = socket(AF_INET, SOCK_STREAM, 0)
    try #require(socketFD >= 0)
    defer { close(socketFD) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    func bindListener() -> Int32 {
      withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
    try #require(bindListener() == -1 && errno == EADDRINUSE)

    try whileRunning()
    if let output {
      var readable = pollfd(
        fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
      let ready = poll(&readable, 1, 5_000)
      try #require(ready == 1 && readable.revents & Int16(POLLIN) != 0)
      try #require(invocation.finished.wait(timeout: .now() + .milliseconds(250)) == .timedOut)
    }
    if let signal {
      try #require(kill(invocation.child.processIdentifier, signal) == 0)
    } else {
      try gate.write(contentsOf: Data("\(exitCode)\n".utf8))
    }
    let result = try fixture.result(invocation, timeout: .seconds(10))
    #expect(invocation.child.terminationReason == .exit)
    #expect(result.status == exitCode, Comment(rawValue: result.error))
    #expect(workersExited(), "Fixture workers still alive: \(owned)")
    #expect(bindListener() == 0)
    if leavingDescendants {
      #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }
    #expect(ContinuousClock.now < cleanupDeadline, "Cleanup exceeded the fixture watchdog budget")
    #expect(peer.isRunning)
    try afterExit()
  }

  @Test func foregroundIgnoresPlannedReplacementDuringStartup() throws {
    let fixture = try LifecycleFixture()
    defer { fixture.remove() }
    try fixture.succeeds(["up", "-d", "--no-deps", "web"])
    try fixture.setDigest("sha256:" + String(repeating: "2", count: 64), for: "web")
    _ = try fixture.takeActions()
    try Data().write(to: fixture.directory.appendingPathComponent("release-db-from-web"))
    defer { try? fixture.succeeds(["down"]) }

    let result = try fixture.invoke(["up", "--exit-code-from", "db", "--no-attach", "web", "web"])
    #expect(result.status == 41, Comment(rawValue: result.error))
    let actions = try fixture.takeActions()
    #expect(actions.filter { $0 == "delete lifecycle-web-1" }.count == 1)
    #expect(actions.filter { $0 == "start lifecycle-web-1" }.count == 1)
    #expect(try fixture.record("lifecycle-web-1")["status"]["state"] == "stopped")
  }
}

private struct LifecycleFixture {
  let directory: URL
  let binary: URL

  init() throws {
    let manager = FileManager.default
    binary = try composeExecutable()
    directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(
      at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
    let container = directory.appendingPathComponent("container")
    try Self.fakeContainer.write(to: container, atomically: true, encoding: .utf8)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: container.path)
    try """
    name: lifecycle
    services:
      db:
        image: alpine:db
        network_mode: none
      web:
        image: alpine:web
        network_mode: none
        depends_on:
          - db
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let initial = "sha256:" + String(repeating: "1", count: 64)
    try setDigest(initial, for: "db")
    try setDigest(initial, for: "web")
  }

  func remove() {
    let manager = FileManager.default
    for name in [
      "logging-gate", "runtime-exit", "start-release", "observer-release", "create-release",
      "probe-gate",
    ] {
      closeFixturePipe(directory.appendingPathComponent(name))
    }
    let records = directory.appendingPathComponent("records")
    let entries =
      (try? manager.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)) ?? []
    for entry in entries where ["release", "start-gate"].contains(entry.pathExtension) {
      closeFixturePipe(entry)
    }
    try? manager.removeItem(at: directory)
  }

  func exitOnStart() throws {
    try Data().write(to: directory.appendingPathComponent("exit-on-start"))
  }

  func holdAttachedForRuntimeReset() throws {
    let fifo = directory.appendingPathComponent("runtime-exit")
    try #require(mkfifo(fifo.path, 0o600) == 0)
  }

  func prepareShutdownGate(ignoringSignals: Bool, blockOutput: Bool, leavingDescendants: Bool)
    throws -> (
      gate: FileHandle, descendantLease: FileHandle?
    )
  {
    try #"""
    use strict;
    use warnings;
    use Errno qw(EINTR);
    use Fcntl qw(LOCK_SH O_RDWR);
    use IO::Socket::INET;
    use POSIX qw(WIFEXITED WEXITSTATUS);

    my ($name, $defer_removal) = @ARGV;
    my $leave_descendants = \#(leavingDescendants ? 1 : 0);
    my $finish = sub {
      unlink "records/$name.json" or die "auto-remove $name: $!";
      exit $_[0];
    };
    alarm 30;
    pipe(my $port_in, my $port_out) or die "pipe: $!";
    my $worker = fork // die "fork: $!";
    if ($worker) {
      close $port_out;
      my $status;
      if ($leave_descendants) {
        $SIG{INT} = sub { $finish->(130) };
        $SIG{TERM} = sub { $finish->(143) };
      } elsif (defined $name) {
        $SIG{INT} = sub { $status = 130; kill 'INT', $worker; };
        $SIG{TERM} = sub { $status = 143; kill 'TERM', $worker; };
        $SIG{ALRM} = sub { $status = 124; kill 'KILL', $worker; };
        \#(ignoringSignals ? "$SIG{INT} = $SIG{TERM} = 'IGNORE';" : "")
      }
      if (defined(my $endpoint = <$port_in>)) {
        my ($port, @descendants) = split ' ', $endpoint;
        open my $ready, '>', 'shutdown-ready.new' or die "ready: $!";
        print $ready join(' ', $port, $$, $worker, @descendants), "\n";
        close $ready or die "close: $!";
        rename 'shutdown-ready.new', 'shutdown-ready' or die "rename: $!";
      }
      if ($leave_descendants) {
        sysopen my $gate, 'shutdown-gate', O_RDWR or die "gate: $!";
        my $result = <$gate> // '';
        $finish->($result =~ /\A\d+\n\z/ ? int($result) : 125);
      }
      while (waitpid($worker, 0) < 0) {
        die "waitpid: $!" unless $! == EINTR;
      }
      my $result = $?;
      exit 125 unless defined $name;
      if ($defer_removal) {
        open my $marker, '>', "records/$name.json.removing" or die "mark $name: $!";
        close $marker or die "mark $name: $!";
      } else {
        unlink "records/$name.json" or die "auto-remove $name: $!";
      }
      exit($status // (WIFEXITED($result) ? WEXITSTATUS($result) : 125));
    }
    close $port_in;
    $SIG{INT} = $SIG{TERM} = 'DEFAULT';
    if ($leave_descendants) {
      open STDIN, '<', '/dev/null' or die "stdin: $!";
      open STDOUT, '>', '/dev/null' or die "stdout: $!";
      open STDERR, '>', '/dev/null' or die "stderr: $!";
      my $grandchild = fork // die "fork: $!";
      if ($grandchild) {
        close $port_out;
        alarm 30;
        while (waitpid($grandchild, 0) < 0) {
          die "waitpid: $!" unless $! == EINTR;
        }
        exit 0;
      }
    }
    alarm 25;
    my $gate;
    if ($leave_descendants) {
      open $gate, '<', 'shutdown-descendants' or die "lease: $!";
    } else {
      sysopen $gate, 'shutdown-gate', O_RDWR or die "gate: $!";
    }
    my $socket = IO::Socket::INET->new(
      LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1
    ) or die "listen: $!";
    print $port_out join(' ', $socket->sockport(), $leave_descendants ? ($$) : ()), "\n";
    close $port_out or die "port: $!";
    if ($leave_descendants) {
      flock($gate, LOCK_SH) or die "lock: $!";
      exit 0;
    }
    \#(blockOutput ? #"print STDOUT "x" x (4 * 1024 * 1024) or die "stdout: $!";"# : "")
    my $result = <$gate> // '';
    exit($result =~ /\A\d+\n\z/ ? int($result) : 125);
    """#.write(
      to: directory.appendingPathComponent("shutdown-helper.pl"), atomically: true, encoding: .utf8)
    let fifo = directory.appendingPathComponent("shutdown-gate")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let fd = open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    let gate = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard leavingDescendants else { return (gate, nil) }
    let path = directory.appendingPathComponent("shutdown-descendants").path
    let lock = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    try #require(lock >= 0)
    let lease = FileHandle(fileDescriptor: lock, closeOnDealloc: true)
    try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
    return (gate, lease)
  }

  func resetRuntime(replacing: Bool = false) throws {
    let id = "lifecycle-db-1"
    let unavailable = directory.appendingPathComponent("runtime-down")
    try Data().write(to: unavailable)
    var database = try record(id)
    var status = database["status"].object
    status["state"] = "stopped"
    status.removeValue(forKey: "startedDate")
    database["status"] = .object(status)
    if replacing { database["configuration"]["creationDate"] = "2026-01-02T00:00:00Z" }
    try database.json().write(
      to: directory.appendingPathComponent("records/\(id).json"), atomically: true, encoding: .utf8)
    let signal = try FileHandle(forWritingTo: directory.appendingPathComponent("runtime-exit"))
    try signal.write(contentsOf: Data("1\n".utf8))
    try signal.close()
    let observed = directory.appendingPathComponent("runtime-observed")
    let poll = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + .seconds(5)
    while !FileManager.default.fileExists(atPath: observed.path), DispatchTime.now() < deadline {
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    }
    try #require(FileManager.default.fileExists(atPath: observed.path))
    try FileManager.default.removeItem(at: unavailable)
  }

  func waitForDatabaseExit() throws -> Value {
    let deadline = DispatchTime.now() + .seconds(5)
    let poll = DispatchSemaphore(value: 0)
    var row: Value = .null
    repeat {
      let result = try invoke(["ps", "-a", "--format", "json", "db"])
      try #require(result.status == 0, Comment(rawValue: result.error))
      row = try Value.parseJSON(result.output)
      if ["created", "exited"].contains(row["State"].string ?? "") { return row }
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    } while DispatchTime.now() < deadline
    Issue.record("database supervision did not finish")
    return row
  }

  func writeProject(_ yaml: String) throws {
    try ("name: lifecycle\n" + yaml).write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
  }

  var scheduledJobID: String { "lifecycle-backup-job-" + digest("lifecycle.backup").prefix(12) }

  func scheduledHealthFile() throws -> URL {
    let root = directory.appendingPathComponent(
      "Library/Application Support/container-compose/files/\(digest("lifecycle"))/\(digest(scheduledJobID))"
    )
    let lease = try Value.parseJSON(
      String(contentsOf: root.appendingPathComponent("health-monitor"), encoding: .utf8))
    let observer = try #require(lease["observer"].string.flatMap(UUID.init(uuidString:)))
    return root.appendingPathComponent("health-observation-\(observer.uuidString).json")
  }

  func withImmutableScheduledHealth<T>(_ body: () throws -> T) throws -> T {
    let file = try scheduledHealthFile()
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    try #require(fd >= 0)
    defer { close(fd) }
    var info = stat()
    try #require(fstat(fd, &info) == 0)
    try #require(info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1)
    try #require(info.st_uid == geteuid() && info.st_flags & UInt32(UF_IMMUTABLE) == 0)
    let saved = try Data(contentsOf: file)
    try #require(fchflags(fd, info.st_flags | UInt32(UF_IMMUTABLE)) == 0)
    defer { #expect(fchflags(fd, info.st_flags) == 0) }
    let result = try body()
    #expect(try Data(contentsOf: file) == saved)
    return result
  }

  func holdScheduleRegistration(_ registration: URL) throws -> FileHandle {
    let fd = open(registration.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    try #require(fd >= 0)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    return handle
  }

  var backupRegistration: URL {
    directory.appendingPathComponent(
      "Library/Application Support/container-compose/jobs/\(digest("lifecycle"))/\(digest("backup")).json"
    )
  }

  var scheduledHostsSettings: URL {
    directory.appendingPathComponent(
      "Library/Application Support/container-compose/files/\(digest("lifecycle"))/\(digest(scheduledJobID))/hosts.json"
    )
  }

  var scheduledHostFile: URL {
    directory.appendingPathComponent(
      "Library/Application Support/container-compose/hosts/\(digest("lifecycle"))/\(digest(scheduledJobID))"
    )
  }

  func prepareQueuedJobReplacement(failure: String, prerequisite: Bool = false) throws {
    try recoverMissedScheduledJob(
      code: 19, restart: false, existingRun: true, extraHosts: true, prerequisite: prerequisite)
    let manager = FileManager.default
    let volumes = directory.appendingPathComponent("scheduled-volumes")
    try manager.createDirectory(at: volumes, withIntermediateDirectories: false)
    let names = ["prior-job-data", "shared-job-data"]
    for name in names {
      let volume: Value = [
        "id": .string(name),
        "configuration": [
          "labels": [Label.project: "lifecycle", "com.apple.container.resource.anonymous": ""]
        ],
      ]
      try Data(volume.json().utf8).write(to: volumes.appendingPathComponent(name))
    }
    _ = try putLabeledContainer(
      "unrelated-volume-user", service: "outside", state: "stopped",
      labels: [Label.project: "other"], volume: "shared-job-data")
    var prior = try record(scheduledJobID)
    prior["configuration"]["mounts"] = .array(
      names.map { ["type": ["volume": ["name": .string($0)]]] })
    let path = directory.appendingPathComponent("records/\(scheduledJobID).json")
    try Data(prior.json().utf8).write(to: path, options: .atomic)
    try "\(scheduledHostsSettings.path)\n".write(
      to: directory.appendingPathComponent("scheduled-hosts-settings-path"), atomically: true,
      encoding: .utf8)
    try "\(failure)\n".write(
      to: directory.appendingPathComponent("scheduled-runtime-fault"), atomically: true,
      encoding: .utf8)
  }

  func scheduledVolumeIDs() throws -> [String] {
    try FileManager.default.contentsOfDirectory(
      atPath: directory.appendingPathComponent("scheduled-volumes").path
    ).sorted()
  }

  func expectWithdrawalWhileAttached(_ id: String, in consumer: String) throws {
    var current = try record(id)
    try #require(current["status"]["state"] == "running")
    current["status"]["state"] = "stopped"
    let path = directory.appendingPathComponent("records/\(id).json")
    try Data(current.json().utf8).write(to: path, options: .atomic)
    try expectAddresses([], for: id, in: consumer)
    let fd = open(path.path + ".release", O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    try #require(fd >= 0, "the native attachment must still be reading its release gate")
    close(fd)
  }

  func startScheduledHostPublisher() throws {
    let missedFire = Date.now.addingTimeInterval(-180)
    let schedule = try missedSchedule(missedFire)
    try writeProject(
      """
      jobs:
        backup:
          image: alpine:db
          networks: [shared]
          triggers: {schedule: ["\(schedule)"]}
      networks:
        shared: {external: true}
      """)
    try recoverSchedules(missedFire)
  }

  func restartBackupSchedule(whileInactive: () throws -> Void = {}) throws {
    try interruptJobSupervisor(backupRegistration)
    try whileInactive()
    try Data().write(to: directory.appendingPathComponent("trace-scheduled-inventory"))
    try succeeds(["create"])
    _ = try waitForAction(prefix: "scheduled inventory 1")
  }

  func leaveInactiveBackupSchedule() throws {
    let manager = FileManager.default
    let folder = directory.appendingPathComponent(
      "Library/Application Support/container-compose/jobs/\(digest("lifecycle"))")
    let path = folder.appendingPathComponent(digest("backup") + ".json")
    try succeeds(["create"])
    var registration = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    try succeeds(["down"])
    registration["token"] = .string(UUID().uuidString)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(registration.json().utf8).write(to: path, options: .atomic)
  }

  func missedSchedule(_ date: Date) throws -> String {
    let fields = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
    return "\(try #require(fields.minute)) \(try #require(fields.hour)) * * *"
  }

  func recoverSchedules(
    _ missedFire: Date, command: [String] = ["create"], environment: [String: String] = [:]
  ) throws {
    let manager = FileManager.default
    let folder = directory.appendingPathComponent(
      "Library/Application Support/container-compose/jobs/\(digest("lifecycle"))")
    try succeeds(["create"], environment: environment)
    let registrations = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }.map { ($0, try Data(contentsOf: $0)) }
    try succeeds(["down"])
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    for (path, data) in registrations {
      try data.write(to: path)
      try manager.setAttributes(
        [.modificationDate: missedFire.addingTimeInterval(-60)], ofItemAtPath: path.path)
    }
    try succeeds(command, environment: environment)
  }

  func waitForAction(prefix: String) throws -> [String] {
    let file = directory.appendingPathComponent("actions")
    let fd = open(file.path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    let queue = kqueue()
    try #require(queue >= 0)
    defer { close(queue) }
    var change = kevent64_s()
    change.ident = UInt64(fd)
    change.filter = Int16(EVFILT_VNODE)
    change.flags = UInt16(EV_ADD | EV_CLEAR)
    change.fflags = UInt32(NOTE_WRITE)
    try #require(kevent64(queue, &change, 1, nil, 0, 0, nil) == 0)
    let deadline = DispatchTime.now() + .seconds(10)
    while true {
      let log = try String(contentsOf: file, encoding: .utf8)
      let actions = log.split(whereSeparator: \.isNewline).map(String.init)
      if actions.contains(where: { $0.hasPrefix(prefix) }) { return actions }
      let now = DispatchTime.now()
      try #require(now < deadline, "missing container action \(prefix) after \(actions)")
      let remaining = Int(deadline.uptimeNanoseconds - now.uptimeNanoseconds)
      var timeout = timespec(tv_sec: remaining / 1_000_000_000, tv_nsec: remaining % 1_000_000_000)
      let count = kevent64(queue, nil, 0, &change, 1, 0, &timeout)
      try #require(count >= 0 || errno == EINTR)
    }
  }

  func recoverMissedScheduledJob(
    code: Int, restart: Bool, existingRun: Bool = false, modelEndpoint: String? = nil,
    interruptSchedule: Bool = false, extraHosts: Bool = false, prerequisite: Bool = false,
    volumeSource: String? = nil
  ) throws {
    let manager = FileManager.default
    let missedFire = Date.now.addingTimeInterval(-180)
    let utc = try #require(TimeZone(identifier: "UTC"))
    let fields = Calendar(identifier: .gregorian).dateComponents(
      in: utc, from: missedFire)
    let minute = try #require(fields.minute)
    let hour = try #require(fields.hour)
    var yaml = """
      jobs:
        backup:
          image: alpine:db
          network_mode: none
          triggers:
            schedule:
              - {cron: "\(minute) \(hour) * * *", timezone: UTC, concurrency: forbid}
              - {cron: "\(minute) \(hour) * * *", timezone: UTC, concurrency: queue}
      """
    if modelEndpoint != nil {
      yaml += "\n    models: [model]\nmodels:\n  model: {model: 'ai/test:latest'}\n"
    }
    if extraHosts { yaml += "\n    extra_hosts: {backup-target: 192.0.2.19}\n" }
    if let volumeSource { yaml += "\n    volumes_from: [container:\(volumeSource):ro]\n" }
    if prerequisite {
      yaml += """

            depends_on:
              zprepare: {condition: service_completed_successfully}
          zprepare:
            image: alpine:db
            network_mode: none
            triggers: {manual: true}

        """
      try Data().write(to: directory.appendingPathComponent("complete-scheduled-prerequisite"))
    }
    try writeProject(yaml)
    let environment = modelEndpoint.map { ["COMPOSE_MODEL_ENDPOINT": $0] } ?? [:]
    try "\(code) \(restart ? 1 : 0)\n".write(
      to: directory.appendingPathComponent("job-result"), atomically: true, encoding: .utf8)
    try succeeds(["create"], environment: environment)
    let folder = directory.appendingPathComponent(
      "Library/Application Support/container-compose/jobs/\(digest("lifecycle"))")
    let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    let registration = try #require(files.first)
    let contents = try Data(contentsOf: registration)
    try succeeds(["down"])
    if existingRun {
      try Data().write(to: directory.appendingPathComponent("observe-existing-job"))
      let labels: Value = [
        Label.project: "lifecycle", Label.service: "backup", Label.job: "backup",
        Label.oneOff: "true", Label.runID: .string(UUID().uuidString),
        Label.hash: "prior-config",
      ]
      let prior: Value = [
        "id": .string(scheduledJobID),
        "configuration": [
          "creationDate": "2025-12-30T00:00:00Z",
          "image": ["descriptor": ["digest": "prior-image"]],
          "labels": labels,
        ],
        "status": ["state": "running", "startedDate": "2025-12-31T00:00:00Z"],
      ]
      try prior.json().write(
        to: directory.appendingPathComponent("records/\(scheduledJobID).json"), atomically: true,
        encoding: .utf8)
    }
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    try contents.write(to: registration)
    try manager.setAttributes(
      [.modificationDate: missedFire.addingTimeInterval(-60)], ofItemAtPath: registration.path)
    let accountedMinute = Int(Date.now.timeIntervalSince1970 / 60)
    try succeeds(["create"], environment: environment)
    if existingRun {
      try waitForScheduleCursor(registration, through: accountedMinute)
      if interruptSchedule {
        try interruptJobSupervisor(registration)
        try succeeds(["create"], environment: environment)
      }
    }
  }

  private func waitForScheduleCursor(_ registration: URL, through minute: Int) throws {
    let fd = open(registration.path, O_RDONLY | O_CLOEXEC)
    try #require(fd >= 0)
    defer { close(fd) }
    let queue = kqueue()
    try #require(queue >= 0)
    defer { close(queue) }
    var event = kevent64_s()
    event.ident = UInt64(fd)
    event.filter = Int16(EVFILT_VNODE)
    event.flags = UInt16(EV_ADD | EV_CLEAR)
    event.fflags = UInt32(NOTE_ATTRIB)
    try #require(kevent64(queue, &event, 1, nil, 0, 0, nil) == 0)
    let deadline = DispatchTime.now() + .seconds(10)
    while true {
      var info = stat()
      try #require(fstat(fd, &info) == 0)
      if info.st_mtimespec.tv_sec / 60 >= minute { return }
      let now = DispatchTime.now()
      try #require(now < deadline, "scheduled fire was not accounted")
      let remaining = Int(deadline.uptimeNanoseconds - now.uptimeNanoseconds)
      var timeout = timespec(tv_sec: remaining / 1_000_000_000, tv_nsec: remaining % 1_000_000_000)
      let count = kevent64(queue, nil, 0, &event, 1, 0, &timeout)
      try #require(count >= 0 || errno == EINTR)
    }
  }

  private func interruptJobSupervisor(_ registration: URL) throws {
    let observed = directory.appendingPathComponent("existing-job-observed")
    let rawPID = try String(contentsOf: observed, encoding: .utf8)
    let pid = try #require(pid_t(rawPID.trimmingCharacters(in: .whitespacesAndNewlines)))
    let record = try Value.parseJSON(String(contentsOf: registration, encoding: .utf8))
    let token = try #require(record["token"].string)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-ww", "-o", "command=", "-p", String(pid)]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let command = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    try #require(process.terminationStatus == 0 && pid > 1)
    try #require(
      command.trimmingCharacters(in: .whitespacesAndNewlines)
        == "\(binary.path) __schedule \(token)")

    let queue = kqueue()
    try #require(queue >= 0)
    defer { close(queue) }
    var event = kevent64_s()
    event.ident = UInt64(pid)
    event.filter = Int16(EVFILT_PROC)
    event.flags = UInt16(EV_ADD | EV_ONESHOT)
    event.fflags = UInt32(NOTE_EXIT)
    try #require(kevent64(queue, &event, 1, nil, 0, 0, nil) == 0)
    try #require(kill(pid, SIGKILL) == 0)
    var timeout = timespec(tv_sec: 5, tv_nsec: 0)
    try #require(kevent64(queue, nil, 0, &event, 1, 0, &timeout) == 1)
    try #require(event.ident == UInt64(pid) && event.fflags & UInt32(NOTE_EXIT) != 0)
  }

  func finishExistingJob(exitCode: Int? = nil) throws {
    var prior = try record(scheduledJobID)
    prior["status"]["state"] = "stopped"
    if let exitCode { prior["status"]["exitCode"] = .int(exitCode) }
    try prior.json().write(
      to: directory.appendingPathComponent("records/\(scheduledJobID).json"), atomically: true,
      encoding: .utf8)
  }

  func waitForScheduledJob(
    service: String = "backup", until matches: (Value) -> Bool
  ) throws -> Value {
    let deadline = DispatchTime.now() + .seconds(5)
    let poll = DispatchSemaphore(value: 0)
    let cleaned = directory.appendingPathComponent("job-cleaned")
    var row: Value = .null
    repeat {
      if FileManager.default.fileExists(atPath: cleaned.path) {
        let result = try invoke(["ps", "-a", "--format", "json"])
        try #require(result.status == 0, Comment(rawValue: result.error))
        let rows = try result.output.split(whereSeparator: \.isNewline).map {
          try Value.parseJSON(String($0))
        }
        row = rows.first { $0["Service"].string == service } ?? .null
        if matches(row) { return row }
      }
      _ = poll.wait(timeout: .now() + .milliseconds(50))
    } while DispatchTime.now() < deadline
    try #require(FileManager.default.fileExists(atPath: cleaned.path), "runtime cleanup never ran")
    return row
  }

  func writeDetachedRunProject() throws {
    try "secret-payload".write(
      to: directory.appendingPathComponent("secret"), atomically: true, encoding: .utf8)
    try writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          configs: [settings]
          secrets: [{source: token, mode: "0400"}]
          post_start: [{command: [mark-start]}]
      configs:
        settings: {content: settings-payload}
      secrets:
        token: {file: ./secret}
      """)
  }

  func prepareOneOffHealth(image: Value, healthcheck: String) throws {
    try putImageHealthcheck(image)
    try Data().write(to: directory.appendingPathComponent("one-off-health-fixture"))
    try writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          restart: always
          healthcheck: \(healthcheck)
      """)
  }

  func checkOneOffHealthTransitions(_ id: String) throws -> pid_t {
    let gate = directory.appendingPathComponent("probe-gate")
    let phase = directory.appendingPathComponent("one-off-probe-phase")
    let starting = try waitForOneOff(id) { $0["Health"] == "starting" }
    try #require(starting["Health"] == "starting", "health never started")
    let initialProbe = directory.appendingPathComponent("one-off-probe-initial")
    try #require(
      waitForOutput("\n", file: initialProbe.lastPathComponent, timeout: .seconds(5)))
    try FileManager.default.removeItem(at: phase)
    try writeGate("continue", to: gate)
    let unhealthy = try waitForOneOff(id) { $0["Health"] == "unhealthy" }
    try #require(unhealthy["Health"] == "unhealthy", "health never reported failure")

    try Data().write(to: directory.appendingPathComponent("one-off-healthy"))
    let healthy = try waitForOneOff(id) { $0["Health"] == "healthy" }
    try #require(healthy["Health"] == "healthy", "health never recovered")
    try "exit".write(to: phase, atomically: true, encoding: .utf8)
    let lastProbe = directory.appendingPathComponent("one-off-probe-exit")
    try #require(
      waitForOutput("\n", file: lastProbe.lastPathComponent, timeout: .seconds(5)))
    let pid = try #require(
      pid_t(
        String(contentsOf: lastProbe, encoding: .utf8).trimmingCharacters(
          in: .whitespacesAndNewlines)))
    try #require(pid > 1 && kill(pid, 0) == 0)
    return pid
  }

  func waitForOneOff(_ id: String, until matches: (Value) -> Bool) throws -> Value {
    let deadline = DispatchTime.now() + .seconds(5)
    let poll = DispatchSemaphore(value: 0)
    var row: Value = .null
    repeat {
      let result = try invoke(["ps", "-a", "--format", "json"])
      try #require(result.status == 0, Comment(rawValue: result.error))
      row =
        try result.output.split(whereSeparator: \.isNewline).map {
          try Value.parseJSON(String($0))
        }.first { $0["Name"] == .string(id) } ?? .null
      if matches(row) { return row }
      _ = poll.wait(timeout: .now() + .milliseconds(50))
    } while DispatchTime.now() < deadline
    return row
  }

  var projectMutationLock: URL {
    directory.appendingPathComponent(
      "Library/Application Support/container-compose/locks/\(digest("lifecycle")).lock")
  }

  func stagedRunValues(_ id: String) throws -> [String] {
    let mounts = directory.appendingPathComponent("mounts-\(id)")
    let sources = try String(contentsOf: mounts, encoding: .utf8).split(whereSeparator: \.isNewline)
    return try sources.compactMap { source in
      do {
        return try String(contentsOfFile: String(source), encoding: .utf8)
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return nil
      }
    }
  }

  func releaseDetachedRun(_ id: String, code: Int) throws {
    try writeGate(String(code), to: directory.appendingPathComponent("records/\(id).json.release"))
  }

  func writeGate(_ value: String, to gate: URL) throws {
    let fd = open(gate.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else {
      throw ComposeError("expected fixture FIFO at \(gate.path)")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try handle.write(contentsOf: Data("\(value)\n".utf8))
  }

  func waitForDetachedRemoval(_ id: String, expectingReplacement: Bool = false) throws {
    let deadline = DispatchTime.now() + .seconds(5)
    let poll = DispatchSemaphore(value: 0)
    repeat {
      if try containerIDs().contains(id) == expectingReplacement && stagedRunValues(id).isEmpty {
        return
      }
      _ = poll.wait(timeout: .now() + .milliseconds(50))
    } while DispatchTime.now() < deadline
    Issue.record("detached run did not clean up \(id)")
  }

  func setDigest(_ digest: String, for service: String) throws {
    try digest.write(
      to: directory.appendingPathComponent("digest-\(service)"), atomically: true, encoding: .utf8)
  }

  func putForeignContainer(id: String) throws {
    try """
    {"id":"\(id)","configuration":{"labels":{"com.docker.compose.project":"foreign","com.docker.compose.service":"web"}},"status":{"state":"running"}}
    """.write(
      to: directory.appendingPathComponent("records/\(id).json"), atomically: true, encoding: .utf8)
  }

  func putLabeledContainer(
    _ id: String, service: String, state: String, labels: Object = [:], volume: String? = nil
  ) throws -> Value {
    let defaults: Object = [
      Label.project: "lifecycle", Label.service: .string(service), Label.oneOff: "False",
    ]
    var record: Value = [
      "id": .string(id),
      "configuration": [
        "creationDate": "2026-01-01T00:00:00Z", "image": ["reference": "alpine:db"],
        "labels": .object(defaults.merging(labels) { _, custom in custom }),
      ],
      "status": ["state": .string(state)],
    ]
    if let volume {
      record["configuration"]["mounts"] = [["type": ["volume": ["name": .string(volume)]]]]
    }
    try Data(record.json().utf8).write(
      to: directory.appendingPathComponent("records/\(id).json"))
    return record
  }

  func putAnonymousVolumes(_ names: [String], initRuns: [String: String] = [:]) throws {
    let volumes: [Value] = names.map { name in
      var labels: Object = [
        Label.project: "lifecycle", "com.apple.container.resource.anonymous": "",
      ]
      if let runID = initRuns[name] { labels[Label.runID] = .string(runID) }
      return ["id": .string(name), "configuration": ["labels": .object(labels)]]
    }
    try Data(Value.array(volumes).json().utf8).write(
      to: directory.appendingPathComponent("volumes.json"))
  }

  func putImages(_ entries: [(String, String?, String?)]) throws {
    let folder = directory.appendingPathComponent("images")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for (tag, owner, service) in entries {
      let digest = "sha256:" + digest(tag)
      try setDigest(digest, for: tag)
      var labels: Value = [:]
      if let owner { labels[Label.project] = .string(owner) }
      if let service { labels[Label.service] = .string(service) }
      let image: Value = [
        "configuration": [
          "name": .string("alpine:\(tag)"), "descriptor": ["digest": .string(digest)],
        ],
        "variants": [
          [
            "platform": ["os": "linux", "architecture": "arm64"],
            "config": ["config": ["Labels": labels]],
          ]
        ],
      ]
      try image.json().write(
        to: folder.appendingPathComponent(tag), atomically: true, encoding: .utf8)
    }
  }

  func putImageHealthcheck(_ test: Value) throws {
    let blobs = directory.appendingPathComponent("container-data/content/blobs/sha256")
    try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    func store(_ value: Value, mediaType: String) throws -> Value {
      let json = try value.json()
      let id = digest(json)
      try json.write(
        to: blobs.appendingPathComponent(id), atomically: true, encoding: .utf8)
      return [
        "digest": .string("sha256:" + id), "size": .int(json.utf8.count),
        "mediaType": .string(mediaType),
      ]
    }
    func manifest(arch: String, test: Value) throws -> Value {
      let config = try store(
        [
          "config": [
            "Healthcheck": ["Test": test, "Interval": 10_000_000, "Retries": 1],
            "Shell": ["/bin/ash", "-c"],
          ]
        ], mediaType: "application/vnd.oci.image.config.v1+json")
      var variant = try store(
        ["schemaVersion": 2, "config": config, "layers": []],
        mediaType: "application/vnd.oci.image.manifest.v1+json")
      variant["platform"] = ["os": "linux", "architecture": .string(arch)]
      return variant
    }
    let other = try manifest(arch: "amd64", test: ["CMD", "wrong-platform-probe"])
    let selected = try manifest(arch: "arm64", test: test)
    let root = try store(
      ["schemaVersion": 2, "manifests": [other, selected]],
      mediaType: "application/vnd.oci.image.index.v1+json")
    try setDigest(try #require(root["digest"].string), for: "db")
    try Data().write(to: directory.appendingPathComponent("health-image"))
  }

  func containerIDs() throws -> [String] {
    try FileManager.default.contentsOfDirectory(
      atPath: directory.appendingPathComponent("records").path
    )
    .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
  }

  func putTeardownResources(
    _ kind: String, _ entries: [(id: String, key: String?, project: String)]
  ) throws {
    let key = kind == "network" ? Label.network : Label.volume
    let resources = entries.map { entry -> Value in
      var labels: Object = [Label.project: .string(entry.project)]
      if let value = entry.key { labels[key] = .string(value) }
      return ["id": .string(entry.id), "configuration": ["labels": .object(labels)]]
    }
    try Data(Value.array(resources).json().utf8).write(
      to: directory.appendingPathComponent("\(kind)s.json"))
  }

  func putNetworks(_ names: [String]) throws {
    let networks = names.map { name -> Value in
      let subnet = name == "egress" ? 3 : (name == "private" ? 2 : 1)
      return ["id": .string(name), "status": ["ipv4Gateway": .string("10.90.\(subnet).1")]]
    }
    try Value.array(networks).json().write(
      to: directory.appendingPathComponent("networks.json"), atomically: true, encoding: .utf8)
  }

  func record(_ id: String) throws -> Value {
    try Value.parseJSON(
      String(contentsOf: directory.appendingPathComponent("records/\(id).json"), encoding: .utf8))
  }

  func withMismatchedPublisherIdentity(_ id: String, _ check: () throws -> Void) throws {
    let path = directory.appendingPathComponent("records/\(id).json")
    let original = try Data(contentsOf: path)
    var copy = try record(id)
    copy["configuration"]["creationDate"] = "2026-01-02T00:00:00Z"
    copy["status"]["state"] = "running"
    try Data(copy.json().utf8).write(to: path, options: .atomic)
    defer { try? original.write(to: path, options: .atomic) }
    try check()
  }

  func address(_ id: String, network: String? = nil) throws -> String {
    let endpoint = try record(id)["status"]["networks"].array.first {
      network == nil || $0["network"].string == network
    }
    return try #require(
      endpoint?["ipv4Address"].string?.split(separator: "/").first.map(String.init))
  }

  func addresses(_ hostname: String, in id: String) throws -> Set<String> {
    let mount = try record(id)["configuration"]["mounts"].array.first {
      $0["destination"] == "/etc/hosts"
    }
    let path = try #require(mount?["source"].string)
    let hosts = try String(contentsOfFile: path, encoding: .utf8)
    return Set(
      hosts.split(whereSeparator: \.isNewline).compactMap { row in
        let fields = row.split(whereSeparator: \.isWhitespace)
        guard fields.dropFirst().contains(where: { $0.lowercased() == hostname.lowercased() })
        else { return nil }
        return fields.first.map(String.init)
      })
  }

  func expectAddresses(_ expected: Set<String>, for hostname: String, in id: String) throws {
    let deadline = DispatchTime.now() + .seconds(10)
    let poll = DispatchSemaphore(value: 0)
    var actual = try addresses(hostname, in: id)
    while actual != expected && .now() < deadline {
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(40)))
      actual = try addresses(hostname, in: id)
    }
    #expect(actual == expected)
  }

  func publications(for name: String) throws -> [String] {
    let url = directory.appendingPathComponent("publications-\(name)")
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
      .map(String.init)
  }

  func takeActions() throws -> [String] {
    let url = directory.appendingPathComponent("actions")
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let actions = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
      .map(String.init)
    try FileManager.default.removeItem(at: url)
    return actions
  }

  func prepareWaitLogs(fails: Bool = false, gatedService: String) throws {
    try Data().write(to: directory.appendingPathComponent("wait-log-fixture"))
    let startup = fails ? "" : ", start_period: 1m, start_interval: 50ms"
    let health = "healthcheck: {test: [CMD, wait-log-probe], interval: 50ms, retries: 1\(startup)}"
    try writeProject(
      """
      services:
        db:
          image: alpine:db
          network_mode: none
          \(gatedService == "db" ? health : "")
        web:
          image: alpine:web
          network_mode: none
          \(gatedService == "web" ? health : "")
      """)
  }

  func releaseWaitReadiness() throws {
    try Data().write(to: directory.appendingPathComponent("wait-log-ready"))
  }

  func prepareNativeWaitLog() throws -> URL {
    try prepareWaitLogs(gatedService: "web")
    try succeeds(["create"])
    let id = "lifecycle-db-1"
    var native = try record(id)
    native["status"]["state"] = "running"
    native["status"]["startedDate"] = "2026-01-01T01:00:00Z"
    try Data(native.json().utf8).write(
      to: directory.appendingPathComponent("records/\(id).json"), options: .atomic)
    let bundle = directory.appendingPathComponent("container-data/containers/\(id)")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    let log = bundle.appendingPathComponent("stdio.log")
    try Data("older history\n".utf8).write(to: log)
    return log
  }

  func prepareLogGate(seed: String = "") throws {
    let fifo = directory.appendingPathComponent("logging-gate")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    try Data(seed.utf8).write(to: directory.appendingPathComponent("logging-seed"))
  }

  func awaitLiveOutput(_ message: String, file: String) throws {
    let deadline = DispatchTime.now() + .seconds(5)
    var received: Bool
    repeat {
      try releaseLogGate("attach-ready")
      received = waitForOutput(message, file: file, timeout: .milliseconds(100))
    } while !received && DispatchTime.now() < deadline
    try #require(received)
  }

  func releaseLogGate(_ command: String) throws {
    let fifo = directory.appendingPathComponent("logging-gate")
    let poll = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + .seconds(5)
    var fd: Int32
    repeat {
      fd = open(fifo.path, O_WRONLY | O_NONBLOCK)
      if fd >= 0 { break }
      try #require(errno == ENXIO)
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    } while DispatchTime.now() < deadline
    try #require(fd >= 0)
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: Data((command + "\n").utf8))
  }

  func terminateSupervisionProcess(_ role: String) throws {
    let supervisor = try #require(
      managedOutputFiles().first { $0.lastPathComponent == "supervisor" })
    let token = try String(contentsOf: supervisor, encoding: .utf8)
    let finder = Process()
    finder.executableURL = URL(fileURLWithPath: "/bin/ps")
    finder.arguments = ["-axww", "-o", "pid=,command="]
    let listing = Pipe()
    finder.standardOutput = listing
    try finder.run()
    let lines = String(
      decoding: listing.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    finder.waitUntilExit()
    try #require(finder.terminationStatus == 0)
    let command = "\(binary.path) \(role) lifecycle db lifecycle-db-1 \(token) "
    let expected = role == "__supervise" ? String(command.dropLast()) : command
    let matches = lines.split(separator: "\n").compactMap { line -> pid_t? in
      let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
      guard parts.count == 2 else { return nil }
      let arguments = parts[1].trimmingCharacters(in: .whitespaces)
      guard role == "__supervise" ? arguments == expected : arguments.hasPrefix(expected) else {
        return nil
      }
      return pid_t(parts[0])
    }
    try #require(matches.count == 1)
    try #require(kill(matches[0], SIGKILL) == 0)
  }

  func managedOutputFiles() throws -> [URL] {
    let root = directory.appendingPathComponent(
      "Library/Application Support/container-compose/files")
    let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
    return paths.map { root.appendingPathComponent($0) }
  }

  func waitForOutput(
    _ line: String, file name: String = "output", timeout: DispatchTimeInterval = .seconds(25)
  ) -> Bool {
    let file = directory.appendingPathComponent(name)
    let poll = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + timeout
    repeat {
      if (try? String(contentsOf: file, encoding: .utf8))?.contains(line) == true { return true }
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    } while DispatchTime.now() < deadline
    return false
  }

  func invoke(_ arguments: [String], environment: [String: String] = [:]) throws -> (
    status: Int32, error: String, output: String
  ) {
    try result(launch(arguments, environment: environment))
  }

  struct Invocation {
    let child: Process
    let finished: DispatchSemaphore
    let output: URL
    let diagnostics: URL
  }

  func launch(
    _ arguments: [String], environment: [String: String] = [:], capture: String = "",
    input: FileHandle = .nullDevice, terminalOutput: FileHandle? = nil
  ) throws -> Invocation {
    let child = Process()
    child.executableURL = binary
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = environment.merging([
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]) { _, fixture in fixture }
    child.standardInput = input
    let output = directory.appendingPathComponent(capture + "output")
    try Data().write(to: output)
    let stdout = try FileHandle(forWritingTo: output)
    defer { try? stdout.close() }
    child.standardOutput = terminalOutput ?? stdout
    let diagnostics = directory.appendingPathComponent(capture + "diagnostics")
    try Data().write(to: diagnostics)
    let stderr = try FileHandle(forWritingTo: diagnostics)
    defer { try? stderr.close() }
    child.standardError = stderr
    let finished = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in finished.signal() }
    try child.run()
    return Invocation(child: child, finished: finished, output: output, diagnostics: diagnostics)
  }

  func result(_ invocation: Invocation, timeout: DispatchTimeInterval = .seconds(30)) throws
    -> (status: Int32, error: String, output: String)
  {
    let child = invocation.child
    guard invocation.finished.wait(timeout: .now() + timeout) == .success else {
      kill(child.processIdentifier, SIGKILL)
      child.waitUntilExit()
      let arguments = child.arguments ?? []
      throw ComposeError("timed out running compose \(arguments.joined(separator: " "))")
    }
    return (
      child.terminationStatus,
      try String(contentsOf: invocation.diagnostics, encoding: .utf8),
      try String(contentsOf: invocation.output, encoding: .utf8)
    )
  }

  func succeeds(_ arguments: [String], environment: [String: String] = [:]) throws {
    let result = try invoke(arguments, environment: environment)
    try #require(result.status == 0, Comment(rawValue: result.error))
  }

  private static let fakeContainer = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    action=$1
    shift
    if [ "$action" = volume ] && [ "$1" = create ] && [ -p init-volume-create-gate ]; then
      shift
      labels= sep=
      while [ "$1" = --label ]; do
        value=
        case "$2" in *=*) value=${2#*=} ;; esac
        labels="$labels$sep\"${2%%=*}\":\"$value\""
        sep=,
        shift 2
      done
      [ "$#" -eq 1 ] || exit 92
      exec 6<>init-volume-create-gate
      printf '{"id":"%s","configuration":{"labels":{%s}}}\n' "$1" "$labels" >"scheduled-volumes/$1"
      printf 'init volume created\n' >>actions
      read -r -t 8 release <&6 && [ "$release" = release ] || exit 97
      exit 0
    fi
    if [ "$action" = start ] && [ -p phase-start-notice ]; then
      for phase_name do :; done
      case "$phase_name" in
        lifecycle-db-1)
          exec 7<>phase-start-notice
          read -r -t 15 ready <&7 && [ "$ready" = ready ] || exit 95
          ;;
        lifecycle-zpeer-1)
          exec 7<>phase-start-notice
          exec 8<>phase-start-gate
          printf 'blocked launch entered\n' >>actions
          printf 'ready\n' >&7
          read -r -t 15 unblock <&8 || {
            printf 'blocked launch reached its own deadline\n' >>actions
            exit 96
          }
          ;;
        lifecycle-web-1)
          exec 8<>phase-start-gate
          printf 'release\n' >&8
          ;;
      esac
    fi
    \#(fixturePipeWriter)
    read_fixture_gate() {
      while [ -p "$1" ]; do
        read -r -t 1 "$3" <&"$2" && return 0
      done
      return 1
    }
    read_fixture_gate_once() {
      read_fixture_gate "$1" 6 "$2" 6<>"$1"
    }
    wait_for_exit() {
      read_fixture_gate "$1" 7 result || exit 0
      [ "$result" != teardown ] || exit 0
    }
    update_start() {
      path=$1
      state=$2
      count=1
      if [ -f "$path.starts" ]; then count=$(($(cat "$path.starts") + 1)); fi
      printf '%s\n' "$count" >"$path.starts"
      started=$(printf '2026-01-01T01:00:%02dZ' "$count")
      sed -E "s/\"state\":\"stopped\"(,\"startedDate\":\"[^\"]*\")?/\"state\":\"$state\",\"startedDate\":\"$started\"/" "$path" >"$path.new"
      mv "$path.new" "$path"
    }
    finish_job_after_inventory() {
      if [ -f "$path.attached" ]; then
        read -r supervisor attached restart <"$path.attached"
        if [ "$PPID" -eq "$supervisor" ] && ! kill -0 "$attached" 2>/dev/null; then
          if [ "$restart" -eq 1 ]; then
            sed -e 's/"state":"running"/"state":"stopped"/' \
                -e 's/2026-01-01T01:00:00Z/2026-01-01T02:00:00Z/' "$path" >"$path.new"
          else
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
          fi
          mv "$path.new" "$path"
          rm "$path.attached"
          touch job-cleaned
        fi
      fi
    }
    finish_later() {
      update_start "$1" running
      printf '%s 4\n' "$$" >"$path.exiting"
    }
    stop_web_after_dependency_write() {
      if [ -f foreground-tail-reader ] && read -r reader <foreground-tail-reader &&
          kill -0 "$reader" 2>/dev/null; then
        exec 7<>foreground-tail-request
        exec 8<>foreground-tail-ack
        printf 'tail\n' >&7
        read -r -t 4 sent <&8 || exit 93
        [ "$sent" != teardown ] || exit 93
        printf '%s\n' "$sent" >>foreground-tail-sent
        path=records/lifecycle-web-1.json
        sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
        mv "$path.new" "$path"
      fi
    }
    reject_scheduled_runtime() {
      [ -f deleted-prior-scheduled-run ] || return 0
      [ -f existing-job-observed ] && [ "$PPID" = "$(cat existing-job-observed)" ] || return 0
      [ -f scheduled-runtime-fault ] || return 0
      fault=$(cat scheduled-runtime-fault 2>/dev/null) || return 0
      [ "$fault" = "$1" ] || return 0
      case "$fault" in
        hosts-inventory)
          [ -f "$(cat scheduled-hosts-settings-path)" ] || return 0
          ;;
        volume-delete)
          if [ -f scheduled-cleanup-rejected ]; then
            printf 'scheduled cleanup still blocked\n' >>actions
            exit 96
          fi
          touch scheduled-cleanup-rejected
          ;;
      esac
      if [ "$fault" != volume-delete ]; then rm scheduled-runtime-fault; fi
      printf 'reject scheduled %s\n' "$fault" >>actions
      printf 'temporary runtime failure at %s\n' "$fault" >&2
      exit 96
    }
    case "$action" in
      list)
        if [ -f block-inventory ] && [ -f records/cleanup.json ]; then
          printf 'blocking inventory\n' >>actions
          exec /usr/bin/perl shutdown-helper.pl
        fi
        pending_hosts_removal=false
        if [ "${COMPOSE_TEST_MISS_ATTACHED_START:-}" = 1 ] &&
            [ -p records/gap4-attached-hosts.json.release ]; then
          printf 'missed attached hosts start\n' >>actions
          exit 96
        fi
        if [ -f pending-hosts-removal ] && [ -f records/gap4-attached-hosts.json ]; then
          case "$(ps -o command= -p "$PPID")" in
            *" __observe_start lifecycle web lifecycle-web-1 "*)
              pending_hosts_removal=true
              ;;
          esac
        fi
        if [ -f reject-hosts-inventory ] && [ -f records/gap4-foreign-run.json ] &&
            grep -q '"state":"running"' records/gap4-foreign-run.json; then
          case "$(ps -o command= -p "$PPID")" in
            *" __observe_start lifecycle web lifecycle-web-1 "*)
              rm reject-hosts-inventory
              printf 'reject hosts inventory\n' >>actions
              exit 96
              ;;
          esac
        fi
        if [ -f trace-scheduled-inventory ]; then
          case "$(ps -o command= -p "$PPID")" in
            *" __schedule "*)
              count=0
              if [ -f scheduled-inventory-count ]; then read -r count <scheduled-inventory-count; fi
              printf '%s\n' "$((count + 1))" >scheduled-inventory-count
              printf 'scheduled inventory %s\n' "$((count + 1))" >>actions
              ;;
          esac
        fi
        stop_web_after_dependency_write
        if [ -f waiting-client ] && [ "$PPID" = "$(cat waiting-client)" ] &&
            grep -Fq "$(cat inventory-progress)" diagnostics; then
          exec 7<>inventory-gate
          printf '%s' "$$" >inventory-worker
          read -r -t 12 release <&7 || exit 99
        fi
        if [ -f next-inventory ]; then
          cat next-inventory
          rm next-inventory
          exit 0
        fi
        if [ "${COMPOSE_TEST_ATTACHED_WAIT:-}" = 1 ] && [ -p scheduled-wait-inventory-gate ] &&
            [ -f attached-wait-inventory ] && [ ! -f scheduled-wait-inventory-held ]; then
          exec 8<>scheduled-wait-inventory-gate
          touch scheduled-wait-inventory-held
          printf 'scheduled waiter inventory held\n' >>actions
          read_fixture_gate scheduled-wait-inventory-gate 8 release || exit 99
        fi
        if [ -f attached-finish-later ] || [ -f job-result ]; then
          exec 9>>inventory.lock
          /usr/bin/lockf 9
        fi
        if [ -f runtime-down ]; then
          if [ -f delay-detached-stop ]; then printf 'detached inventory unavailable\n' >>actions; fi
          touch runtime-observed
          exit 96
        fi
        reject_scheduled_runtime volume-inventory
        reject_scheduled_runtime hosts-inventory
        printf '['
        separator=
        for path in records/*.json; do
          [ -f "$path" ] || continue
          if ! record=$(cat "$path" 2>/dev/null); then
            [ ! -f "$path" ] || exit 1
            continue
          fi
          if [ -p scheduled-wait-refresh ] && [ -f scheduled-wait-supervisor ] &&
              [ "$PPID" = "$(cat scheduled-wait-supervisor)" ] &&
              /usr/bin/perl -MFcntl=:flock -e '
                open my $lock, "<", $ARGV[0] or exit 1;
                exit 1 if flock($lock, LOCK_SH | LOCK_NB);
                exit($!{EWOULDBLOCK} ? 0 : 1);
              ' "$(cat scheduled-wait-hosts-lock)"; then
            case "$path:$record" in
              records/lifecycle-backup-job-*.json:*'"state":"running"'*)
                printf 'scheduled wait running refresh\n' >>actions
                ;;
              records/lifecycle-backup-job-*.json:*'"state":"stopped"'*)
                if [ ! -f scheduled-wait-refresh-held ]; then
                  exec 8<>scheduled-wait-refresh
                  touch scheduled-wait-refresh-held
                  printf 'scheduled wait terminal refresh held\n' >>actions
                  read -r -t 12 release <&8 && [ "$release" = release ] || exit 96
                fi
                ;;
            esac
          fi
          if [ -p retry-inventory-gate ] && [ "${count:-0}" -eq 2 ]; then
            case "$path:$record" in
              records/lifecycle-db-1.json:*'"state":"stopped"'*)
                exec 8<>retry-inventory-gate
                printf 'retry inventory held\n' >>actions
                read -r -t 12 release <&8 || exit 96
                [ "$release" = release ] || exit 96
                ;;
            esac
          fi
          if [ -f reject-scheduled-inventory ] && [ -f existing-job-observed ] &&
              [ "$PPID" = "$(cat existing-job-observed)" ]; then
            read -r target remaining <reject-scheduled-inventory
            case "$path:$record" in
              "records/$target.json:"*'"state":"stopped"'*)
                if [ "$remaining" -eq 0 ]; then
                  rm reject-scheduled-inventory
                  printf 'reject scheduled inventory %s\n' "$target" >>actions
                  printf 'temporary inventory failure\n' >&2
                  exit 96
                fi
                printf '%s %s\n' "$target" "$((remaining - 1))" >reject-scheduled-inventory
                ;;
            esac
          fi
          if [ -f "$path.signal-pending" ]; then
            if [ -f "$path.signal-observed" ]; then
              record=$(printf '%s' "$record" | sed 's/"state":"running"/"state":"stopped"/')
              printf '%s\n' "$record" >"$path"
              rm "$path.signal-pending" "$path.signal-observed"
            else
              name=${path##*/}
              printf 'running after stop signal %s\n' "${name%.json}" >>actions
              touch "$path.signal-observed"
            fi
          fi
          case "$path:$record" in
            records/lifecycle-web-1.json:*'"state":"running"'*)
              if [ -f omit-hosts-consumer ] &&
                  ! grep -q '"state":"running"' records/gap4-foreign-run.json 2>/dev/null; then
                case "$(ps -ww -o command= -p "$PPID")" in
                  *" __observe_start lifecycle web lifecycle-web-1 "*)
                    if rm omit-hosts-consumer 2>/dev/null; then
                      printf 'omit running hosts consumer\n' >>actions
                      continue
                    fi
                    ;;
                esac
              fi
              ;;
            records/lifecycle-backup-job-*.json:*'"state":"running"'*)
              if [ -f scheduled-health-backup-attachment ]; then
                read -r owner attachment <scheduled-health-backup-attachment
                if [ "$PPID" = "$owner" ]; then
                  if [ -f reject-next-scheduled-health-inventory ]; then
                    rm reject-next-scheduled-health-inventory
                    printf 'reject scheduled backup inventory once\n' >>actions
                    printf 'temporary scheduled backup inventory failure\n' >&2
                    exit 96
                  fi
                  if [ -f hold-next-scheduled-health-inventory ]; then
                    rm hold-next-scheduled-health-inventory
                    exec 8<>probe-gate
                    printf 'scheduled recovery inventory waiting\n' >>actions
                    read_fixture_gate probe-gate 8 release || exit 96
                    [ "$release" = verified ] || exit 96
                    printf 'scheduled recovery inventory verified\n' >>actions
                  fi
                  if [ -f reject-scheduled-health-inventory ] ||
                      { [ -f "$path.delayed-stop" ] && [ -f delay-detached-stop ] &&
                        ! kill -0 "$attachment" 2>/dev/null; }; then
                    printf 'reject scheduled backup inventory\n' >>actions
                    printf 'scheduled backup inventory unavailable\n' >&2
                    exit 96
                  fi
                elif [ -f scheduled-health-peers-held ]; then
                  case "$(ps -o command= -p "$PPID")" in
                    *" __schedule "*) exit 96 ;;
                  esac
                elif [ -f trace-scheduled-health-recovery ]; then
                  parent=$(ps -ww -o command= -p "$PPID") || parent=
                  case "$parent" in
                    *" __schedule "*) printf 'scheduled recovery peer %s\n' "${parent##* }" >>actions ;;
                  esac
                fi
              fi
              if [ -f scheduled-health-observer-held ] && [ -f scheduled-health-backup-supervisor ]; then
                if [ "$PPID" = "$(cat scheduled-health-backup-supervisor)" ]; then
                  record=$(printf '%s' "$record" |
                    sed -E 's/"state":"running","startedDate":"[^"]*"/"state":"stopped"/')
                else
                  case "$(ps -o command= -p "$PPID")" in
                    *" __schedule "*)
                      printf 'scheduled dependent sees backup before health\n' >>actions
                      ;;
                  esac
                fi
              fi
              ;;
            records/foreign-web-1.json:*'"state":"running"'*)
              if [ -f trace-scheduled-hosts-consumer ]; then
                case "$(ps -o command= -p "$PPID")" in
                  *" __observe_start foreign web foreign-web-1 "*)
                    if [ -f saw-scheduled-hosts-consumer-start ]; then
                      printf 'scheduled hosts consumer refresh\n' >>actions
                    else
                      touch saw-scheduled-hosts-consumer-start
                    fi
                    ;;
                esac
              fi
              ;;
          esac
          printf '%s%s' "$separator" "$record"
          separator=,
          if [ -f "$path.replace-after-list" ] &&
            ! kill -0 "$(cut -d ' ' -f 2 shutdown-ready)" 2>/dev/null; then
            mv "$path.replace-after-list" "$path" || exit 98
          fi
          if [ -f "$path.removing" ]; then
            [ "$(cat "$(cat init-config)")" = initial-value ] || exit 98
            printf 'init config available\n' >>actions
            rm "$path" "$path.removing"
          fi
          if [ -p observer-release ]; then
            case "$record" in
              *startedDate*)
                printf 'inventory %s started\n' "$PPID" >>actions
                if [ -f observer-pid ] && [ "$PPID" = "$(cat observer-pid)" ]; then
                  printf 'observer waiting\n' >>actions
                  read_fixture_gate_once observer-release release || exit 0
                  [ "$release" != teardown ] || exit 0
                  rm observer-release
                fi
                ;;
              *) printf 'inventory %s created\n' "$PPID" >>actions ;;
            esac
          fi
          if [ -f "$path.delayed-stop" ]; then
            printf 'detached runtime reports running\n' >>actions
            if [ -f finish-detached-stop ]; then
              sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
              mv "$path.new" "$path"
              rm "$path.delayed-stop"
            fi
          fi
          if [ -p "$path.start-gate" ]; then
            write_fixture_pipe "$path.start-gate" start
            /usr/bin/lockf -t 5 "$path.start-lock" /usr/bin/true
          fi
          if [ -f "$path.exiting" ]; then
            read -r attached remaining <"$path.exiting"
            if ! kill -0 "$attached" 2>/dev/null; then
              outcome=$(cat attached-finish-later)
              if [ -z "$outcome" ] && [ "$remaining" -gt 1 ]; then
                printf '%s %s\n' "$attached" "$((remaining - 1))" >"$path.exiting"
              else
                if [ "$outcome" = restart ]; then
                  sed -E 's/"state":"running","startedDate":"[^"]*"/"state":"stopped","startedDate":"2026-01-01T02:00:00Z"/' "$path" >"$path.new"
                else
                  sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
                fi
                mv "$path.new" "$path"
                rm "$path.exiting"
                if [ "$outcome" = inventory-error ]; then exit 96; fi
              fi
            fi
          fi
          finish_job_after_inventory
        done
        printf ']\n'
        for pending in records/*.json.pending; do
          [ -f "$pending" ] || continue
          mv "$pending" "${pending%.pending}" || exit 98
        done
        if [ "$pending_hosts_removal" = true ]; then touch saw-pending-hosts-removal; fi
        if [ "${COMPOSE_TEST_ATTACHED_WAIT:-}" = 1 ]; then
          printf 'inventory\n' >>attached-wait-inventory
          if [ -f scheduled-wait-refresh-held ]; then
            if [ -f scheduled-wait-read ]; then
              write_fixture_pipe scheduled-wait-refresh release
            else
              touch scheduled-wait-read
            fi
          fi
        fi
        if [ -f observe-existing-job ]; then
          case "$(ps -o command= -p "$PPID")" in
            *" __schedule "*)
              printf '%s\n' "$PPID" >existing-job-observed.new
              mv existing-job-observed.new existing-job-observed
              ;;
          esac
        fi
        ;;
      image)
        if [ "$1" = pull ]; then
          for ref do :; done
          printf 'pull %s\n' "$ref" >>actions
          exit
        fi
        if [ "$1" = list ]; then
          [ -d images ] || exit 91
          printf '['
          sep=
          for image in images/*; do
            [ -f "$image" ] || continue
            printf '%s' "$sep"
            cat "$image"
            sep=,
          done
          printf ']\n'
          exit
        fi
        if [ "$1" = delete ]; then
          for ref do :; done
          printf 'image delete %s\n' "$ref" >>actions
          rm "images/${ref##*:}"
          exit
        fi
        [ "$1" = inspect ] || exit 91
        if [ -d images ]; then
          file="images/${2##*:}"
          if [ ! -f "$file" ]; then printf 'Error: image not found: %s\n' "$2" >&2; exit 1; fi
          printf '['
          cat "$file"
          printf ']\n'
          exit
        fi
        digest=$(cat "digest-${2##*:}")
        printf '[{"configuration":{"descriptor":{"digest":"%s"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"}}]}]\n' "$digest"
        ;;
      system)
        [ "$*" = 'status --format json' ] || exit 87
        if [ -p scheduled-health-metadata-gate ]; then
          case "$(ps -o command= -p "$PPID")" in
            *" __schedule "*)
              exec 7<>scheduled-health-metadata-gate
              printf 'scheduled health metadata blocked\n' >>actions
              read_fixture_gate scheduled-health-metadata-gate 7 release || exit 0
              [ "$release" != teardown ] || exit 0
              ;;
          esac
        fi
        if [ -f reject-scheduled-health-metadata ] && [ -f scheduled-health-backup-supervisor ] &&
            [ "$PPID" = "$(cat scheduled-health-backup-supervisor)" ]; then
          printf 'reject scheduled health metadata\n' >>actions
          exit 87
        fi
        if [ -p one-off-image-metadata-gate ] && [ -p records/post-start-one-off.json.release ]; then
          exec 7<>one-off-image-metadata-gate
          printf 'one-off image metadata blocked\n' >>actions
          read_fixture_gate one-off-image-metadata-gate 7 release || exit 0
        fi
        if [ -f replacement-native-record ]; then
          mv replacement-native-log container-data/containers/lifecycle-db-1/stdio.log || exit 87
          mv replacement-native-record records/lifecycle-db-1.json || exit 87
        fi
        printf '{"paths":{"appRoot":"%s/container-data"}}\n' "$PWD"
        ;;
      volume|network)
        if [ "$action" = network ] && [ -f networks.json ]; then
          if [ "$1" = delete ]; then
            for name do :; done
            printf 'network delete %s\n' "$name" >>actions
            [ ! -f reject-network-delete ] || exit 29
            exit
          fi
          if [ "$1" = create ]; then exit; fi
          [ "$1" = list ] || exit 92
          cat networks.json
          exit
        fi
        if [ "$action" = volume ] && [ -d scheduled-volumes ]; then
          if [ "$1" = delete ]; then
            for name do :; done
            reject_scheduled_runtime volume-delete
            rm "scheduled-volumes/$name"
            printf 'volume delete %s\n' "$name" >>actions
            exit 0
          fi
          [ "$1" = list ] || exit 92
          if [ -f replacement-scheduled-run ]; then
            for path in records/*.json; do
              grep -q '"prior-config"' "$path" || continue
              mv replacement-scheduled-run "$path" || exit 92
              printf 'replace prior scheduled run\n' >>actions
              break
            done
          fi
          reject_scheduled_runtime volume-list
          printf '['
          separator=
          for volume in scheduled-volumes/*; do
            [ -f "$volume" ] || continue
            printf '%s' "$separator"
            cat "$volume"
            separator=,
          done
          printf ']\n'
          exit 0
        fi
        if [ "$action" = volume ] && [ -f volumes.json ]; then
          if [ "$1" = delete ]; then
            for name do :; done
            printf 'volume delete %s\n' "$name" >>actions
          else
            cat volumes.json
          fi
          exit
        fi
        [ "$1" = list ] || exit 92
        printf '[]\n'
        ;;
      create|run)
        name= labels= image= sep= hosts= network_specs= detached=false init_process= auto_remove=false
        stdio_flags= env_file= temporary_mounts= cidfile=
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --name) name=$2; shift 2 ;;
            --network) network_specs="$network_specs $2"; shift 2 ;;
            --publish) printf '%s\n' "$2" >>"publications-$name"; shift 2 ;;
            --detach) detached=true; shift ;;
            --rm) auto_remove=true; shift ;;
            --cidfile) cidfile=$2; shift 2 ;;
            --tty|--interactive) stdio_flags="$stdio_flags $1"; shift ;;
            --env-file) env_file=$2; shift 2 ;;
            --tmpfs) temporary_mounts="$temporary_mounts $2"; shift 2 ;;
            --env)
              case "$2" in
                MODEL_URL=*) printf '%s\n' "$2" >job-model-environment ;;
                DB_PASSWORD=*|PROVIDERSTORE_URL=*) init_process=$(printf ',"initProcess":{"environment":["%s"]}' "$2") ;;
              esac
              shift 2
              ;;
            --volume)
              case "$2" in
                *:/etc/hosts:ro) hosts=${2%:/etc/hosts:ro} ;;
                *:/settings:ro|*:/run/secrets/token:ro)
                  printf '%s\n' "${2%%:*}" >>"mounts-$name" ;;
              esac
              shift 2
              ;;
            --label)
              labels="$labels$sep\"${2%%=*}\":\"${2#*=}\""
              sep=,
              shift 2
              ;;
            alpine:*) image=$1; shift; break ;;
            *) shift ;;
          esac
        done
        [ -n "$name" ] && [ -n "$image" ] || exit 93
        case "$name" in lifecycle-backup-job-*)
          if [ -n "$env_file" ]; then
            while IFS= read -r entry; do
              case "$entry" in
                http_proxy=*) printf 'scheduled proxy %s\n' "${entry#*=}" >>actions ;;
              esac
            done <"$env_file"
          fi
          ;;
        esac
        if [ "$action" = run ]; then
          if [ "${1:-}" = delay-publication ]; then
            printf '{"id":"%s","configuration":{"labels":{%s}},"status":{"state":"stopped"}}\n' \
              "$name" "$labels" >"records/$name.json.pending"
            exit 44
          fi
          if [ "${1:-}" = wait-before-cidfile ] && [ -p shutdown-gate ]; then
            [ "$auto_remove" = true ] && [ -n "$cidfile" ] || exit 93
            printf '%s' "$cidfile" >init-cidfile
            printf '%s' "$(cat "mounts-$name")" >init-config
            printf '{"id":"%s","configuration":{"labels":{%s}},"status":{"state":"stopped"}}\n' \
              "$name" "$labels" >"records/$name.json"
            exec /usr/bin/perl shutdown-helper.pl "$name" defer-removal
          fi
          if [ -n "$cidfile" ]; then printf '%s' "$name" >"$cidfile" || exit 98; fi
          if [ "$name" = cleanup ] && [ -p shutdown-gate ] && [ "${1#block-}" != "$1" ]; then
            [ "$auto_remove" = true ] || exit 93
            exec /usr/bin/perl -e '
              use strict;
              my ($command, $labels) = @ARGV;
              my $record = "records/cleanup.json";
              my $owner = getppid();
              alarm 20;
              sub signal_received {
                unlink $record;
                exit $_[0] if $command eq "block-hook";
              }
              $SIG{INT} = sub { signal_received(130) };
              $SIG{TERM} = sub { signal_received(143) };
              if ($command eq "block-inventory") {
                open my $gate, ">", $command or die $!;
              }
              open my $file, ">", "$record.new" or die $!;
              print $file qq|{"id":"cleanup","configuration":{"labels":{$labels},"creationDate":"2026-01-01T01:00:00Z","image":{"descriptor":{"digest":"sha256:db"}}},"status":{"state":"running","startedDate":"2026-01-01T01:00:01Z"}}|;
              close $file or die $!;
              rename "$record.new", $record or die $!;
              while (getppid() == $owner && -p "shutdown-gate") { select undef, undef, undef, 0.1; }
            ' -- "$1" "$labels"
          fi
          if [ "${1:-}" = wait-for-shutdown ] && [ -p shutdown-gate ]; then
            [ "$auto_remove" = true ] || exit 93
            digest=$(cat "digest-${image##*:}")
            printf '{"id":"%s","configuration":{"labels":{%s},"image":{"reference":"%s","descriptor":{"digest":"%s"}}},"status":{"state":"running"}}\n' \
              "$name" "$labels" "$image" "$digest" >"records/$name.json"
            exec /usr/bin/perl shutdown-helper.pl "$name"
          fi
          case "$labels" in
            *'"com.docker.compose.hook":"pre_start"'*)
              printf '%s\n' "$network_specs" >> init-networks
              printf '%s\n' "$temporary_mounts" >> init-tmpfs
              printf 'init %s %s\n' "$image" "$*" >> actions
              if [ "$1" = diagnose ]; then
                if IFS= read -r line; then exit 97; fi
                /usr/bin/perl -e '
                  select STDERR if $ARGV[0] eq "stderr";
                  print "old hook output\n";
                  print "line $_\n" for 1..12;
                  print "discarded progress\rhook diagnostic on $ARGV[0]\r\n";
                  print STDOUT "stdout noise" x 16384 if $ARGV[0] eq "stderr";
                ' "$2"
                exit 28
              fi
              if [ "$1" = read-mounted-files ]; then
                while IFS= read -r file; do cat "$file"; done <"mounts-$name" >init-output
              fi
              if [ "$1" = consume-config ]; then
                printf '%s' "$(cat "mounts-$name")" >init-config
                printf '{"id":"%s","configuration":{"labels":{%s}},"status":{"state":"stopped"}}\n' \
                  "$name" "$labels" >"records/$name.json"
                touch "records/$name.json.removing"
              fi
              if [ "$1" = retry ] && [ ! -f tried ]; then touch tried; exit 28; fi
              exit 0
              ;;
          esac
          printf 'run %s %s\n' "$name" "$*" >> actions
          if [ -p run-completion-gate ] && [ "$name" = gate-oneoff ]; then exit 0; fi
          [ "$detached" = true ] || [ -f attached-finish-later ] \
            || [ -f one-off-health-fixture ] || [ -f delay-hosts-run-removal ] || exit 37
        else
          printf 'create %s\n' "$name" >> actions
          case "$name" in lifecycle-backup-job-*) reject_scheduled_runtime create ;; esac
          if [ -f trace-job-stdio ]; then printf 'create-stdio %s%s\n' "$name" "$stdio_flags" >>actions; fi
          if [ -f networks-after-create.json ]; then mv networks-after-create.json networks.json; fi
          if [ -p create-release ]; then
            read_fixture_gate_once create-release release || exit 0
            [ "$release" != teardown ] || exit 0
            if [ "$release" = fail ]; then exit 1; fi
          fi
        fi
        configured= interfaces= mounts= separator=
        if [ -n "$hosts" ]; then
          mounts=$(printf '{"destination":"/etc/hosts","source":"%s","type":{"virtiofs":{}},"options":["ro"]}' "$hosts")
        fi
        if [ -n "$network_specs" ] && [ "$network_specs" != ' none' ]; then
          serial=20
          if [ -f network-sequence ]; then serial=$(($(cat network-sequence) + 1)); fi
          printf '%s\n' "$serial" >network-sequence
        fi
        for spec in $network_specs; do
          network=${spec%%,*}
          [ "$network" != none ] || continue
          mac=
          case "$spec" in *,mac=*) mac=${spec#*,mac=} ;; esac
          case "$network" in private) subnet=2 ;; egress) subnet=3 ;; *) subnet=1 ;; esac
          configured="$configured$separator$(printf '{"network":"%s","options":{"hostname":"%s","macAddress":"%s"}}' "$network" "$name" "$mac")"
          interfaces="$interfaces$separator$(printf '{"network":"%s","ipv4Address":"10.90.%s.%s/24","ipv4Gateway":"10.90.%s.1"}' "$network" "$subnet" "$serial" "$subnet")"
          separator=,
        done
        case "$name" in
          lifecycle-backup-job-*)
            if [ -p scheduled-wait-refresh ]; then interfaces=; fi
            ;;
        esac
        digest=$(cat "digest-${image##*:}")
        platform=
        if [ -f health-image ] && [ "$image" = alpine:db ]; then platform=',"platform":{"os":"linux","architecture":"arm64","variant":"v8"}'; fi
        printf '{"id":"%s","configuration":{"creationDate":"2026-01-01T00:00:00Z","labels":{%s},"image":{"reference":"%s","descriptor":{"digest":"%s"}},"networks":[%s],"mounts":[%s]%s},"status":{"state":"stopped","networks":[%s]}}\n' \
          "$name" "$labels" "$image" "$digest" "$configured" "$mounts" "$platform$init_process" "$interfaces" > "records/$name.json"
        if [ "$action" = create ] && [ -f trace-replacement-creation ]; then
          printf 'created %s\n' "$name" >>actions
        fi
        if [ "$action" = run ]; then
          if [ "$detached" = true ]; then
            update_start "records/$name.json" running
            exit 0
          fi
          if [ "$name" = gap4-attached-hosts ] && [ -f delay-hosts-run-removal ]; then
            [ "$auto_remove" = true ] || exit 93
            path="records/$name.json"
            mkfifo "$path.release"
            exec 7<>"$path.release"
            update_start "$path" running
            printf 'running attached hosts fixture\n' >>actions
            wait_for_exit "$path.release"
            rm "$path.release"
            touch pending-hosts-removal
            printf 'delaying attached hosts removal\n' >>actions
            exit "$result"
          fi
          if [ -f one-off-health-fixture ]; then
            path="records/$name.json"
            mkfifo "$path.release"
            exec 7<>"$path.release"
            update_start "$path" running
            wait_for_exit "$path.release"
            rm "$path.release"
            if [ "$auto_remove" = true ]; then rm "$path"; fi
            exit "$result"
          fi
          finish_later "records/$name.json"
          exit 37
        fi
        ;;
      exec)
        if [ "${2:-}" = slow-output-hook ]; then
          exec /usr/bin/perl slow-output-hook.pl
        fi
        if [ "${2:-}" = shutdown-hook ] && [ -p shutdown-gate ]; then
          printf 'blocking hook\n' >>actions
          exec /usr/bin/perl shutdown-helper.pl
        fi
        if [ "${5:-}" = compose-top ]; then
          printf 'top %s\n' "$1" >>actions
          exit 0
        fi
        if [ "${2:-}" = scheduled-recovery-probe ]; then
          count=0
          if [ -f scheduled-recovery-probe-count ]; then read -r count <scheduled-recovery-probe-count; fi
          count=$((count + 1))
          printf '%s\n' "$count" >scheduled-recovery-probe-count
          exec 8<>probe-gate
          printf 'scheduled recovery probe %s waiting\n' "$count" >>actions
          read_fixture_gate probe-gate 8 release || exit 1
          [ "$release" = healthy ] || exit 1
          printf 'scheduled recovery probe %s accepted\n' "$count" >>actions
          exit 0
        fi
        if [ "${2:-}" = wait-log-probe ]; then
          if [ -f scheduled-health-backup-attachment ] && [ -p probe-gate ]; then
            exec 8<>probe-gate
            printf 'scheduled backup probe waiting\n' >>actions
            read_fixture_gate probe-gate 8 release || exit 0
            [ "$release" != teardown ] || exit 0
            rm probe-gate
          fi
          if [ -f wait-log-ready ]; then
            if [ -f trace-scheduled-health ]; then
              printf 'scheduled backup probe accepted\n' >>actions
            fi
            exit 0
          fi
          if [ -f trace-scheduled-health ]; then
            printf 'scheduled backup probe pending\n' >>actions
          fi
          exit 1
        fi
        if [ -f health-image ] && {
          [ "${1%-*}" = lifecycle-db ] || [ "$1" = health-one-off ] || [ "${1%-*}" = lifecycle-backup-job ]
        }; then
          replica=$1
          shift
          printf 'probe %s\n' "$*" >>actions
          case "$*" in
            peer-probe) grep -q '"state":"running"' records/lifecycle-zpeer-1.json; exit ;;
            replica-probe)
              [ "$replica" = lifecycle-db-1 ] || exit 1
              if [ -f degrade-replica ]; then echo 'replica lost readiness'; exit 42; fi
              if [ -f first-healthy ]; then echo 'first replica healthy' >>actions; fi
              touch first-healthy
              exit 0 ;;
            '/bin/ash -c image-probe'|overriding-probe)
              printf 'private probe output\n'
              printf 'private probe output\n' >&2
              exit 0 ;;
            failing-probe) printf 'database unavailable\n' >&2; exit 17 ;;
            one-off-probe)
              if [ -f one-off-probe-phase ]; then
                phase=$(cat one-off-probe-phase)
                exec 8<>probe-gate
                printf '%s\n' "$$" >"one-off-probe-$phase"
                remaining=15
                while [ -p probe-gate ] && [ "$remaining" -gt 0 ]; do
                  if read -r -t 1 release <&8; then
                    [ "$release" != teardown ] || exit 0
                    break
                  fi
                  remaining=$((remaining - 1))
                done
                [ -p probe-gate ] || exit 0
              fi
              test -f one-off-healthy
              exit ;;
            changing-probe)
              phase=$(cat probe-phase)
              if [ -f "seen-$phase" ]; then printf 'repeat %s\n' "$phase" >>actions; fi
              touch "seen-$phase"
              case "$phase" in
                ready) printf 'private probe output\n'; exit 0 ;;
                second) printf '\033[31msecond failure sample-credential\033[0m\n' >&2 ;;
                *) printf '%s failure\n' "$phase" ;;
              esac
              exit 29 ;;
            long-line-probe)
              printf 'first byte'
              awk 'BEGIN { for (i=0;i<32000;i++) printf "x" }'
              printf 'end of report'
              exit 27 ;;
            silent-probe) exit 23 ;;
            shutdown-probe) exec /usr/bin/perl shutdown-helper.pl ;;
            timeout-probe)
              exec 7<>probe-gate
              printf '%s\n' "$$" >>probe-pids
              read -r -t 30 release <&7 || :
              exit 1 ;;
            large-probe)
              printf 'first line\n'
              awk 'BEGIN { for (i=0;i<100000;i++) printf "x"; print ""; for (i=1;i<=20;i++) print "line " i }'
              printf 'last line\n' >&2
              exit 42 ;;
          esac
          exit 1
        fi
        if [ "$1" = --user ] && [ "$2" = 0 ] && [ "$3" = --workdir ]; then
          for mode do :; done
          printf 'guest %s %s\n' "$mode" "$5" >>actions
          if [ "$mode" = freeze ] && [ -f reject-freeze ]; then exit 17; fi
          exit 0
        fi
        printf 'exec %s\n' "$*" >>actions
        ;;
      kill)
        printf 'kill %s %s\n' "$2" "$4" >>actions
        path="records/$4.json"
        if [ -f "kill-$4.race" ]; then
          rm "$path"
          echo "Error: container with ID $4 not found" >&2
          exit 1
        fi
        if [ -p "$path.release" ]; then
          write_fixture_pipe "$path.release" 143
        elif [ -f finish-on-stop-signal ]; then
          [ "$2" = SIGUSR1 ] || exit 92
          touch "$path.signal-pending"
        elif { [ -p native-log-gate ] || [ -p shutdown-gate ]; } && [ "$4" = lifecycle-db-1 ]; then
          sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
          mv "$path.new" "$path"
        fi
        ;;
      logs)
        for name do :; done
        if [ -p foreground-tail-request ] && [ "$*" = "--follow lifecycle-db-1" ]; then
          exec 7<>foreground-tail-request
          exec 8<>foreground-tail-ack
          printf 'dependency attached\n'
          printf '%s\n' "$$" >foreground-tail-reader
          while read -r -t 8 request <&7 && [ "$request" = tail ]; do
            printf 'final dependency output\n'
            printf 'final dependency output\n' >&8
          done
          exit 0
        fi
        if [ ! -p native-log-gate ]; then
          log="container-data/containers/$name/stdio.log"
          if [ -f "$log" ]; then
            if [ "$1" = -n ]; then tail -n "$2" "$log"; else cat "$log"; fi
          fi
          exit 0
        fi
        [ "$*" = "-n 0 --follow $name" ] || exit 95
        exec 7<>native-log-gate
        read -r -t 12 line <&7 || exit 93
        printf '%s\n' "$line"
        read -r -t 12 line <&7 || exit 93
        printf '%s\n' "$line"
        ;;
      start|stop|delete)
        for name do :; done
        printf '%s %s\n' "$action" "$name" >> actions
        if [ "$action" = start ] && [ -f trace-job-stdio ]; then
          printf 'start-stdio %s\n' "$*" >>actions
          if [ -t 0 ]; then
            echo 'start-input terminal' >>actions
          elif [ -p /dev/stdin ]; then
            echo 'start-input pipe' >>actions
          else
            echo 'start-input closed' >>actions
          fi
        fi
        if [ "$action" = stop ] && [ -f finish-on-stop-signal ]; then
          printf '%s\n' "$*" >stop-arguments
        fi
        path="records/$name.json"
        if [ -f "$action-$name.race" ]; then
          case "$(cat "$action-$name.race")" in
            remove) rm "$path" ;;
            replace)
              printf '{"id":"%s","configuration":{"labels":{"com.docker.compose.project":"foreign"}},"status":{"state":"running"}}\n' "$name" >"$path"
              ;;
            offline) rm "$path"; touch runtime-down ;;
            keep) echo "runtime rejected $action" >&2; exit 46 ;;
          esac
          echo "Error: container with ID $name not found" >&2
          exit 1
        fi
        [ -f "$path" ] || exit 94
        if [ "$action" = start ] && [ "$name" = lifecycle-db-1 ] && [ -f hold-native-start ]; then
          exec /usr/bin/perl shutdown-helper.pl
        fi
        if [ "$action" = start ] && [ "$1" = --attach ]; then
          if [ -f reject-start ]; then
            printf '%s\n' 'guest could not start' >&2
            exit 29
          fi
          if [ -f read-attached-input ]; then
            printf 'before attachment\n'
            update_start "$path" running
            result=91
            if IFS= read -r -t 8 line; then
              printf 'reply:%s\n' "$line"
              if perl -e 'alarm 5; exit(defined getc(STDIN) ? 1 : 0)'; then
                printf 'final diagnostic\n' >&2
                result=37
              fi
            fi
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            exit "$result"
          fi
          if [ -f hosts-observer-fixture ]; then
            mkfifo "$path.release"
            exec 7<>"$path.release"
            if [ -p scheduled-wait-refresh ]; then
              printf '%s\n' "$PPID" >scheduled-wait-supervisor
            fi
            update_start "$path" running
            wait_for_exit "$path.release"
            rm "$path.release"
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            exit "$result"
          fi
          if [ -f secret ] || [ -f one-off-health-fixture ]; then
            mkfifo "$path.release"
            exec 7<>"$path.release"
            if [ -f scheduled-health-peers-held ]; then
              case "$name" in
                lifecycle-backup-job-*)
                  printf '%s %s\n' "$PPID" "$$" >scheduled-health-backup-attachment ;;
              esac
            fi
            if [ -f scheduled-health-observer-held ]; then
              case "$name" in
                lifecycle-backup-job-*) printf '%s\n' "$PPID" >scheduled-health-backup-supervisor ;;
              esac
            fi
            update_start "$path" running
            wait_for_exit "$path.release"
            rm "$path.release"
            if [ -f delay-detached-stop ]; then
              touch "$path.delayed-stop"
              exit "$result"
            fi
            if grep -q '"com.docker.compose.project":"lifecycle"' "$path"; then
              sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
              mv "$path.new" "$path"
            fi
            exit "$result"
          fi
          if [ -f wait-log-fixture ]; then
            mkfifo "$path.release"
            exec 7<>"$path.release"
            echo "boot $name"
            echo "diagnostic $name" >&2
            update_start "$path" running
            code=0
            while read -r -t 20 line <&7; do
              case "$line" in
                teardown) break ;;
                143) code=143; break ;;
                *) printf '%s\n' "$line" ;;
              esac
            done
            rm "$path.release"
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            exit "$code"
          fi
          if [ -f health-image ] && [ "${name%-*}" = lifecycle-db ]; then
            mkfifo "$path.release"
            exec 7<>"$path.release"
            echo 'service output'
            update_start "$path" running
            wait_for_exit "$path.release"
            rm "$path.release"
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            exit "$result"
          fi
          if [ -p run-completion-gate ] && [ "$name" != lifecycle-zpeer-1 ]; then
            case "$name" in
              lifecycle-db-1)
                exec 7<>run-completion-gate
                update_start "$path" running
                status=0
                read -r -t 6 release <&7 || status=97
                sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
                mv "$path.new" "$path"
                [ "$status" = 0 ] || exit "$status"
                ;;
              lifecycle-web-1)
                update_start "$path" stopped ;;
              *) exit 98 ;;
            esac
            printf 'complete %s\n' "$name" >>actions
            exit 0
          fi
          if [ -f release-db-from-web ]; then
            mkfifo "$path.release"
            exec 7<>"$path.release"
            update_start "$path" running
            if [ "$name" = lifecycle-web-1 ]; then
              echo 'hidden output'
              write_fixture_pipe records/lifecycle-db-1.json.release 41
            fi
            wait_for_exit "$path.release"
            if [ "$name" = lifecycle-db-1 ]; then echo 'reused replica'; fi
            rm "$path.release"
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            exit "$result"
          fi
          if [ -p runtime-exit ]; then
            exec 7<>runtime-exit
            update_start "$path" running
            wait_for_exit runtime-exit
            rm runtime-exit
            exit "$result"
          fi
          if [ -f job-result ]; then
            read -r code restart <job-result
            case "$name" in
              lifecycle-zprepare-job-*)
                if [ -f complete-scheduled-prerequisite ]; then code=0; fi
                if [ -f hold-job-start ]; then
                  exec 8>>"$path.start-lock"
                  /usr/bin/lockf 8
                  mkfifo "$path.start-gate.new"
                  exec 6<>"$path.start-gate.new"
                  mv "$path.start-gate.new" "$path.start-gate"
                  read_fixture_gate "$path.start-gate" 6 release || exit 0
                  exec 6>&-
                  [ "$release" != teardown ] || exit 0
                  rm "$path.start-gate"
                fi
                ;;
            esac
            sed 's/"state":"stopped"/"state":"running","startedDate":"2026-01-01T01:00:00Z"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            printf '%s %s %s\n' "$PPID" "$$" "$restart" >"$path.attached.new"
            mv "$path.attached.new" "$path.attached"
            exit "$code"
          fi
          if [ -f attached-finish-later ]; then
            finish_later "$path"
            exit 37
          fi
          if [ -p logging-gate ]; then
            exec 9<>logging-gate
            if [ "$name" = lifecycle-db-1 ] && [ -f "$path.starts" ] && [ -p retry-start-gate ]; then
              exec 8<>retry-start-gate
              printf 'retry start held\n' >>actions
              read -r -t 12 release <&8 || exit 96
              [ "$release" = release ] || exit 96
            fi
            printf '%s' "$$" >logging-pid
            if [ -p observer-release ]; then printf '%s' "$PPID" >observer-pid; fi
            update_start "$path" running
            cat logging-seed
            code=0
            while read_fixture_gate logging-gate 9 part; do
              case "$part" in
                teardown) exit 0 ;;
                finish) break ;;
                finish:*) /bin/echo after || :; code=${part#finish:}; break ;;
                finish-reloaded:*)
                  printf 'after reload\n'
                  printf 'final diagnostic\n' >&2
                  sed -E 's/"state":"running","startedDate":"[^"]*"/"state":"stopped"/' "$path" >"$path.new"
                  mv "$path.new" "$path"
                  exit "${part#finish-reloaded:}" ;;
                read-input) read -r -t 5 line; printf 'got input %s\n' "$line" >>actions ;;
                err-*) if [ -f "$part" ]; then cat "$part" >&2; fi ;;
                *) if [ -f "$part" ]; then cat "$part"; fi ;;
              esac
            done
            [ -p logging-gate ] || exit 0
            sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            exit "$code"
          fi
          if [ -f logging-output ]; then
            if [ -p observer-release ]; then printf '%s' "$PPID" >observer-pid; fi
            cat logging-output
            if [ -f logging-error ]; then echo 'guest diagnostic' >&2; fi
            update_start "$path" stopped
            exit 0
          fi
          if [ -f exit-on-start ]; then
            if [ -p start-release ] && [ ! -f "$path.starts" ]; then
              read_fixture_gate_once start-release release || exit 0
              [ "$release" != teardown ] || exit 0
            fi
            if [ -f partial-start ]; then printf 'first\nsecond'; else printf 'first\nsecond\n'; fi
            if [ -f hold-first-start ] && [ ! -f "$path.starts" ]; then
              mkfifo "$path.release"
              exec 7<>"$path.release"
              update_start "$path" running
              wait_for_exit "$path.release"
              rm "$path.release"
              sed 's/"state":"running"/"state":"stopped"/' "$path" >"$path.new"
              mv "$path.new" "$path"
              exit "$result"
            fi
            update_start "$path" stopped
            exit 37
          fi
        fi
        if [ "$action" = stop ] && [ -p "$path.release" ]; then
          if [ "$name" = lifecycle-db-2 ] && [ -p scale-stop-gate ]; then
            write_fixture_pipe "$path.release" "retiring output"
            exec 8<>scale-stop-gate
            printf 'retiring %s\n' "$name" >>actions
            read -r -t 8 release <&8
          fi
          write_fixture_pipe "$path.release" 143
          exit 0
        fi
        case "$action" in
          start)
            sed -E 's/"state":"stopped"(,"startedDate":"[^"]*")?/"state":"running","startedDate":"2026-01-01T01:00:00Z"/' "$path" >"$path.new"
            mv "$path.new" "$path"
            if [ -p run-completion-gate ] && [ "$name" = lifecycle-zpeer-1 ]; then
              exec 7<>run-completion-gate
              printf 'release\n' >&7
            fi
            ;;
          stop) sed 's/"state":"running"/"state":"stopped"/' "$path" > "$path.new" && mv "$path.new" "$path" ;;
          delete)
            if [ -f "$path.replace-on-delete" ]; then
              mv "$path.replace-on-delete" "$path" || exit 98
            fi
            if [ -f reject-detached-delete ]; then
              printf '%s\n' 'fixture-secret-marker' >&2
              exit 72
            fi
            if [ -d scheduled-volumes ] && grep -q '"prior-config"' "$path"; then
              rm "$path"
              touch deleted-prior-scheduled-run
            else
              rm "$path"
            fi
            if [ -f reject-start ] && [ -f job-result ]; then touch job-cleaned; fi
            ;;
        esac
        ;;
      *) exit 95 ;;
    esac
    """#
}
