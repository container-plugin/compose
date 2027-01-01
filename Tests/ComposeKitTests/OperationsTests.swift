import Foundation
import Testing

@testable import ComposeKit

struct OperationsTests {
  @Test func publishedPortRangesIncludeEveryHostAndTargetPair() throws {
    let record = try container(state: "running")
    let ports = record.operationPorts
    #expect(ports.map(\.hostEndpoint) == ["[::1]:5542", "[::1]:5543"])
    #expect(ports.map(\.target) == [5432, 5433])
    #expect(ports.map(\.proto) == ["tcp", "tcp"])
    #expect(OperationPort.display(ports) == "[::1]:5542->5432/tcp, [::1]:5543->5433/tcp")
  }

  @Test func stoppedContainersDistinguishCreatedAndExitedWithoutAnExitCode() throws {
    let created = try container(state: "stopped")
    let exited = try container(state: "stopped", startedDate: "2026-12-25T12:00:00Z")
    let createdOutput = created.operationSummary(noTrunc: true)
    let exitedOutput = exited.operationSummary(noTrunc: true)
    #expect(createdOutput["State"] == "created")
    #expect(exitedOutput["State"] == "exited")
    #expect(exitedOutput["Status"] == "Exited")
    #expect(exitedOutput["ExitCode"].isNull)
  }

  @Test func undatedLinuxGuestsNeedConfirmationBeforeReportingCreated() throws {
    var raw = try container(state: "stopped").raw
    raw["configuration"]["runtimeHandler"] = "container-runtime-linux"
    let guest = try ContainerRecord(raw)
    let restored = guest.operationSummary(noTrunc: true)
    #expect(restored["State"] == "stopped")
    #expect(restored["Status"] == "Stopped")
    #expect(restored["ExitCode"].isNull)
    let current = guest.operationSummary(noTrunc: true, created: [guest.id])
    #expect(current["State"] == "created")
    let observed = guest.operationSummary(noTrunc: true, observedExitCode: 23)
    #expect(observed["State"] == "exited")
    #expect(observed["ExitCode"] == 23)
  }

  @Test func nativeCreationMustFollowServerLaunchEvenWithinTheSameSecond() {
    let server = NativeStart.Server(pid: 42, birth: .init(seconds: 100, microseconds: 500_000))
    #expect(!server.predates(Date(timeIntervalSince1970: 100.25)))
    #expect(!server.predates(Date(timeIntervalSince1970: 100.5)))
    #expect(server.predates(Date(timeIntervalSince1970: 100.75)))
    #expect(!NativeStart.Server(pid: 42, birth: nil).predates(Date(timeIntervalSince1970: 101)))
  }

  @Test(arguments: [Int32(0), 37])
  func savedNativeExitRequiresTheSamePreciseStart(_ code: Int32) throws {
    let root = URL(fileURLWithPath: "/test/container")
    let server = NativeStart.Server(pid: 42, birth: .init(seconds: 100, microseconds: 500))
    let created = Date(timeIntervalSinceReferenceDate: 800_000_000.125)
    let started = created.addingTimeInterval(3)
    let first = NativeStart(root: root, server: server, created: created, started: started)
    let data = try JSONEncoder().encode(NativeExitStatus(start: first, code: code))
    let saved = try JSONDecoder().decode(NativeExitStatus.self, from: data)
    #expect(saved.code(matching: first) == code)

    let later = started.addingTimeInterval(0.25)
    let formatter = ISO8601DateFormatter()
    try #require(formatter.string(from: started) == formatter.string(from: later))
    let restarted = NativeStart(root: root, server: server, created: created, started: later)
    let replaced = NativeStart(
      root: root, server: server, created: created.addingTimeInterval(0.25), started: started)
    let reloaded = NativeStart(
      root: root, server: .init(pid: server.pid, birth: .init(seconds: 101, microseconds: 500)),
      created: created, started: started)
    let otherRoot = NativeStart(
      root: root.appendingPathComponent("other"), server: server, created: created, started: started
    )
    for different in [restarted, replaced, reloaded, otherRoot] {
      #expect(saved.code(matching: different) == nil)
    }
    #expect(saved.code(matching: nil) == nil)
  }

  @Test func psNoTruncPreservesTheFullCommandAndIdentifiers() throws {
    let record = try container(state: "running")
    let full = record.operationSummary(noTrunc: true)
    let partial = record.operationSummary(noTrunc: false)
    #expect(full["ID"] == "sample-database-2")
    #expect(full["Command"] == "\"postgres --config-file=/etc/postgresql.conf\"")
    #expect(full["Service"] == "database")
    #expect(partial["Command"] != full["Command"])
    #expect(full["Publishers"].array.count == 2)
  }

  @Test func operationsRejectInvalidInputsBeforeReadingInventory() throws {
    let project = Project(
      name: "sample", directory: URL(fileURLWithPath: "/"), files: [], model: [:])
    let cases = [
      (Options(command: "port", arguments: ["database", "65536"]), "private port"),
      (Options(command: "logs", flags: ["since": ["not-a-time"]]), "invalid --since time"),
      (Options(command: "cp", arguments: ["database:/data"]), "usage: compose cp"),
      (Options(command: "exec", arguments: ["database"]), "usage: compose exec"),
      (Options(command: "commit"), "REPOSITORY"),
      (Options(command: "wait"), "usage: compose wait [OPTIONS] SERVICE"),
    ]
    for (options, expected) in cases {
      let engine = Engine(project: project, options: options, cli: AppleCLI(dryRun: true))
      let error = #expect(throws: ComposeError.self) { try engine.operate() }
      #expect(error?.description.contains(expected) == true, Comment(rawValue: options.command))
    }
  }

  private func container(state: String, startedDate: Value = .null) throws -> ContainerRecord {
    let raw: Value = [
      "id": "sample-database-2",
      "configuration": [
        "image": ["reference": "postgres:17"],
        "initProcess": [
          "executable": "postgres", "arguments": ["--config-file=/etc/postgresql.conf"],
        ],
        "labels": .object([
          Label.project: "sample", Label.service: "database", Label.number: "2",
        ]),
        "publishedPorts": [
          [
            "hostAddress": "::1", "hostPort": 5542, "containerPort": 5432, "count": 2,
            "proto": "tcp",
          ]
        ],
      ],
      "status": ["state": .string(state), "startedDate": startedDate],
    ]
    return try ContainerRecord(raw)
  }
}
