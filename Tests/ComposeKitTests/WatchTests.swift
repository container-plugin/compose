import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct WatchTests {
  @Test(arguments: [
    (["--exit-code-from", "task"], Int32(37), false, Int32(37)),
    (["--exit-code-from", "web"], 37, false, 143),
    (["--abort-on-container-exit"], 0, false, 0),
    (["--abort-on-container-exit"], 37, false, 37),
    (["--abort-on-container-failure"], 37, false, 37),
    (["--abort-on-container-failure"], 0, true, 7),
    (["--abort-on-container-failure"], 0, true, 0),
  ])
  func upWatchReturnsTheMonitoredExitStatus(
    _ options: [String], _ firstExit: Int32, _ exitWeb: Bool, _ expected: Int32
  ) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureForegroundWatch("sync")
    let child = try fixture.startForegroundWatch(options, services: ["web", "task"])
    defer { fixture.finishForegroundWatch(child) }
    try fixture.waitFor(child) {
      fixture.diagnostics.contains("Watch enabled") && fixture.watchReady("task", start: 1)
        && fixture.watchReady("web", start: 1)
    }
    let task = try fixture.runningWatchPID("task", start: 1)
    let web = try fixture.runningWatchPID("web", start: 1)

    try fixture.releaseWatchService("task", with: firstExit)
    if exitWeb {
      try fixture.waitFor(child) { fixture.watchState("task") == "stopped" }
      try fixture.write("watched/index.txt", "after task completed")
      try fixture.waitFor(child) {
        fixture.calls.contains("copy watch-project-web-1:/work/index.txt")
      }
      try fixture.releaseWatchService("web", with: expected)
    }

    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == expected, Comment(rawValue: fixture.diagnostics))
    #expect(fixture.watchState("task") == "stopped")
    #expect(fixture.watchState("web") == "stopped")
    #expect(fixture.watchState("unrelated") == "running")
    try fixture.waitFor(child, allowExit: true) { fixture.workersExited([task, web]) }
  }

  @Test func upWatchInterruptReapsAnUnresponsiveInventoryClient() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureForegroundWatch("sync")
    try fixture.createUnsupervisedWeb()
    let detached = try fixture.invoke(["start", "web"])
    try #require(detached.status == 0, Comment(rawValue: detached.error))
    let gate = try fixture.prepareBlockedWatchWorker()
    defer { closeFixturePipe(gate) }
    let child = try fixture.startForegroundWatch(
      ["--abort-on-container-exit"], services: ["web"])
    defer { fixture.finishForegroundWatch(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("block-inventory-once", "")
    let ready = fixture.directory.appendingPathComponent("watch-worker-ready")
    try fixture.waitFor(child) { FileManager.default.fileExists(atPath: ready.path) }
    let workers = try fixture.read("watch-worker-ready").split(whereSeparator: \.isWhitespace)
      .dropFirst().compactMap { pid_t($0) }
    try #require(workers.count == 2 && workers.allSatisfy { $0 > 1 && kill($0, 0) == 0 })
    defer {
      closeFixturePipe(gate)
      try? fixture.waitFor(child, allowExit: true) { fixture.workersExited(workers) }
    }
    try #require(kill(child.processIdentifier, SIGTERM) == 0)
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationStatus == 130, Comment(rawValue: fixture.diagnostics))
    try fixture.waitFor(child, allowExit: true) { fixture.workersExited(workers) }
    #expect(fixture.watchState("web") == "stopped")
    #expect(fixture.watchState("unrelated") == "running")
  }

  @Test(arguments: ["restart", "rebuild"])
  func upWatchMonitorsTheRunAfterAPlannedReplacement(_ action: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureForegroundWatch(action)
    let child = try fixture.startForegroundWatch(["--exit-code-from", "web"], services: ["web"])
    defer { fixture.finishForegroundWatch(child) }
    try fixture.waitFor(child) {
      fixture.diagnostics.contains("Watch enabled") && fixture.watchReady("web", start: 1)
    }
    let first = try fixture.runningWatchPID("web", start: 1)

    try fixture.write("watched/index.txt", "start a new run")
    try fixture.waitFor(child) { fixture.watchReady("web", start: 2) }
    let second = try fixture.runningWatchPID("web", start: 2)
    try fixture.waitFor(child) { fixture.workersExited([first]) }
    try fixture.releaseWatchService("web", with: 37, start: 2)

    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 37, Comment(rawValue: fixture.diagnostics))
    #expect(fixture.watchState("web") == "stopped")
    #expect(fixture.watchState("unrelated") == "running")
    try fixture.waitFor(child, allowExit: true) { fixture.workersExited([second]) }
  }

  @Test(arguments: [false, true])
  func upWatchSecondInterruptStopsAnUnresponsiveRestart(monitorsExit: Bool) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureWatchedRestart(.interrupt)
    let child = try fixture.startForegroundWatch(
      monitorsExit ? ["--exit-code-from", "web"] : [], services: ["web"])
    defer { fixture.finishForegroundWatch(child) }
    try fixture.beginWatchedRestart(child)

    try #require(kill(child.processIdentifier, SIGINT) == 0)
    try fixture.waitFor(child) { fixture.diagnostics.contains("Gracefully Stopping") }
    try #require(kill(child.processIdentifier, SIGINT) == 0)
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }

    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 130, Comment(rawValue: fixture.diagnostics))
    #expect(fixture.watchState("web") == "stopped")
    #expect(fixture.watchState("unrelated") == "running")
    #expect(try fixture.read("records/watch-project-web-1.start") == "1\n")
  }

  @Test func upWatchReturnsANaturalExitDuringRestart() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureWatchedRestart(.naturalExit)
    let child = try fixture.startForegroundWatch(["--exit-code-from", "web"], services: ["web"])
    defer { fixture.finishForegroundWatch(child) }
    try fixture.beginWatchedRestart(child)
    let first = try fixture.runningWatchPID("web", start: 1)

    try fixture.releaseWatchService("web", with: 37)
    try fixture.waitFor(child) {
      fixture.watchState("web") == "stopped" && fixture.workersExited([first])
    }
    closeFixturePipe(fixture.watchedRestartGate)
    try fixture.waitFor(child, allowExit: true) {
      !child.isRunning || fixture.watchReady("web", start: 2)
    }
    if child.isRunning && fixture.watchReady("web", start: 2) {
      try fixture.releaseWatchService("web", with: 7, start: 2)
    }
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }

    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 37, Comment(rawValue: fixture.diagnostics))
    #expect(fixture.watchState("web") == "stopped")
    #expect(fixture.watchState("unrelated") == "running")
  }

  @Test(arguments: ["sync", "rebuild", "attached-start", "supervised-start"], [false, true])
  func upWatchShutdownReleasesBlockedWorkers(_ operation: String, _ guestExits: Bool) throws {
    let replacement = operation.hasSuffix("-start")
    let action = replacement ? "restart" : operation
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureForegroundWatch(action)
    let gate = try fixture.prepareBlockedWatchWorker()
    if operation == "attached-start" { try fixture.createUnsupervisedWeb() }
    let peerInput = Pipe()
    let peer = Process()
    peer.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    peer.arguments = ["-e", "alarm 30; scalar <STDIN>"]
    peer.standardInput = peerInput
    peer.standardOutput = FileHandle.nullDevice
    try peer.run()
    defer {
      try? peerInput.fileHandleForWriting.close()
      if peer.isRunning { _ = kill(peer.processIdentifier, SIGKILL) }
      peer.waitUntilExit()
    }

    let child = try fixture.startForegroundWatch(
      guestExits ? ["--exit-code-from", "task"] : replacement ? ["--exit-code-from", "web"] : [],
      services: guestExits ? ["web", "task"] : ["web"])
    defer { fixture.finishForegroundWatch(child) }
    defer { closeFixturePipe(gate) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    let supervisor = fixture.serviceRuntime("web").appendingPathComponent("supervisor")
    if replacement {
      try #require(
        FileManager.default.fileExists(atPath: supervisor.path) == (operation == "supervised-start")
      )
      try fixture.write("block-replacement-start", "")
    } else {
      try fixture.write("block-watch-operation", action == "sync" ? "cp" : "build")
    }
    try fixture.write("watched/index.txt", "block a watch operation")
    let ready = fixture.directory.appendingPathComponent("watch-worker-ready")
    try fixture.waitFor(child) { FileManager.default.fileExists(atPath: ready.path) }
    let fields = try fixture.read("watch-worker-ready").split(whereSeparator: \.isWhitespace)
    let port = try #require(fields.first.flatMap { UInt16($0) })
    let workers = fields.dropFirst().compactMap { pid_t($0) }
    try #require(port > 0 && workers.count == 2 && Set(workers).count == 2)
    try #require(workers.allSatisfy { $0 > 1 && kill($0, 0) == 0 })
    defer {
      closeFixturePipe(gate)
      try? fixture.waitFor(child, allowExit: true) { fixture.workersExited(workers) }
    }
    try #require(peer.isRunning)
    if replacement { try #require(fixture.watchState("web") == "stopped") }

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

    if guestExits {
      try fixture.waitFor(child) { fixture.watchReady("task", start: 1) }
      try fixture.releaseWatchService("task", with: 37)
    } else {
      try #require(kill(child.processIdentifier, SIGTERM) == 0)
    }
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationReason == .exit)
    #expect(
      child.terminationStatus == (guestExits ? 37 : 130), Comment(rawValue: fixture.diagnostics))
    try fixture.waitFor(child, allowExit: true) { fixture.workersExited(workers) }
    #expect(bindListener() == 0)
    if operation == "supervised-start" {
      let fd = open(supervisor.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      try #require(fd >= 0)
      defer { close(fd) }
      #expect(flock(fd, LOCK_SH | LOCK_NB) == 0)
    }
    #expect(peer.isRunning)
    #expect(fixture.watchState("web") == "stopped")
    #expect(fixture.watchState("unrelated") == "running")
    #expect(
      fixture.calls.filter { $0 == "start watch-project-web-1" }.count == (replacement ? 2 : 1))
    #expect(!fixture.calls.contains("delete watch-project-web-1"))
    #expect(!fixture.calls.contains("copy watch-project-web-1:/work/index.txt"))
  }

  @Test(arguments: ["startup", "cleanup"])
  func standaloneWatchReleasesBlockedWorkers(_ stage: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureForegroundWatch("rebuild")
    let gate = try fixture.prepareBlockedWatchWorker()
    defer { closeFixturePipe(gate) }
    let unrelated = try fixture.read("records/watch-project-unrelated-1.json")
    let startup = stage == "startup"
    if startup {
      try fixture.write("block-watch-operation", "build")
    } else {
      try fixture.record(
        "watch-project-web-1", project: "watch-project", service: "web", oneOff: false,
        image: "local/web:current", digest: WatchFixture.oldDigest)
      try fixture.write("block-alias-inspection", "")
    }
    let scratch = fixture.directory.appendingPathComponent("scratch")
    let child = try fixture.start(
      startup ? ["watch", "web"] : ["watch", "--no-up", "web"],
      environment: ["TMPDIR": scratch.path])
    defer { fixture.finishForegroundWatch(child) }
    if !startup {
      try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
      try fixture.write("watched/index.txt", "trigger rebuild")
    }
    let ready = fixture.directory.appendingPathComponent("watch-worker-ready")
    try fixture.waitFor(child) { FileManager.default.fileExists(atPath: ready.path) }
    let workers = try fixture.read("watch-worker-ready").split(whereSeparator: \.isWhitespace)
      .dropFirst().compactMap { pid_t($0) }
    try #require(workers.count == 2 && workers.allSatisfy { $0 > 1 && kill($0, 0) == 0 })
    defer {
      closeFixturePipe(gate)
      try? fixture.waitFor(child, allowExit: true) { fixture.workersExited(workers) }
    }
    try #require(kill(child.processIdentifier, startup ? SIGTERM : SIGINT) == 0)
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 0, Comment(rawValue: fixture.diagnostics))
    try fixture.waitFor(child, allowExit: true) { fixture.workersExited(workers) }
    #expect(try fixture.read("records/watch-project-unrelated-1.json") == unrelated)
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    if startup {
      #expect(fixture.watchState("web") == nil)
    } else {
      let alias = try fixture.temporaryImageReference()
      #expect(try fixture.read("images/\(alias).json").contains(WatchFixture.oldDigest))
      #expect(fixture.diagnostics.contains("watch image cleanup for web failed"))
      #expect(!fixture.calls.contains { $0.hasPrefix("image delete ") })
      #expect(fixture.watchState("web") == "running")
    }
  }

  @Test func watchDryRunValidatesAndReturnsWithoutInvokingContainer() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.write("assets/title.txt", "before")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - action: sync
                path: ./assets
                target: /app
                initial_sync: true
        skip:
          image: alpine:3
          develop:
            watch:
              - action: restart
                path: ./missing
      """)
    let result = try fixture.invoke(["watch", "--dry-run", "web"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error.contains("container create watch-project-web-1"))
    #expect(result.error.contains("container start watch-project-web-1"))
    #expect(result.error.contains("[dry-run] watch web"))
    #expect(!result.error.contains("missing"))
    #expect(fixture.calls.allSatisfy { $0 == "list" || $0.hasPrefix("inspect ") })

    let before = fixture.calls
    let orphanPrune = try fixture.invoke(["watch", "--no-up", "--prune", "--dry-run", "web"])
    #expect(orphanPrune.status == 0)
    #expect(orphanPrune.error.contains("[dry-run] watch web"))
    #expect(!orphanPrune.error.contains("container create"))
    #expect(!orphanPrune.error.contains("prune former image"))
    #expect(fixture.calls == before)

    let upWatch = try fixture.invoke(["up", "--watch", "--dry-run", "web"])
    #expect(upWatch.status == 0)
    #expect(upWatch.error.contains("container create watch-project-web-1"))
    #expect(!upWatch.error.contains("container start"))
    #expect(upWatch.error.contains("[dry-run] watch web"))
    let createOnly = try fixture.invoke(["up", "--watch", "--no-start", "--dry-run", "web"])
    #expect(createOnly.status == 0, Comment(rawValue: createOnly.error))
    #expect(createOnly.error.contains("container create watch-project-web-1"))
    #expect(!createOnly.error.contains("container start"))
    #expect(!createOnly.error.contains("[dry-run] watch web"))
    for flag in ["--detach", "--wait", "--no-build"] {
      let conflict = try fixture.invoke(["up", "--watch", flag, "--dry-run", "web"])
      #expect(conflict.status != 0)
      #expect(conflict.error.contains(flag))
    }
    #expect(fixture.calls.allSatisfy { $0 == "list" || $0.hasPrefix("inspect ") })
  }

  @Test func syncSkipsAnEmptyServiceAndContinuesWhenAReplicaAppears() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.write("assets/first.txt", "before")
    try fixture.write(
      "compose.yaml",
      """
      services:
        api:
          image: alpine:3
          develop:
            watch:
              - path: assets
                action: sync+exec
                target: /app
                exec: {command: [refresh]}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("assets/first.txt", "no replicas")
    try fixture.waitFor(child) { fixture.calls.contains("list") }
    try fixture.record("api-1", project: "watch-project", service: "api", oneOff: false)
    try fixture.write("assets/second.txt", "after")
    try fixture.waitFor(child) { fixture.calls.contains("copy api-1:/app/second.txt") }
    try fixture.waitFor(child) { fixture.calls.contains("hook exec api-1 refresh") }
    #expect(
      fixture.calls.filter { $0 != "list" } == [
        "copy api-1:/app/second.txt", "hook exec api-1 refresh",
      ])
    #expect(!fixture.diagnostics.contains("watch update for api failed"))
  }

  @Test func upWatchIncludesSelectedDependenciesUnlessDisabled() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.write("settings.txt", "configured")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          depends_on: [db]
        db:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - {path: settings.txt, action: restart}
        other:
          image: alpine:3
          develop:
            watch:
              - {path: settings.txt, action: restart}
      """)
    let result = try fixture.invoke(["up", "--watch", "--dry-run", "web"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error.contains("[dry-run] watch db"))
    #expect(!result.error.contains("[dry-run] watch other"))
    let excluded = try fixture.invoke(["up", "--watch", "--dry-run", "--no-deps", "web"])
    #expect(excluded.status != 0)
    #expect(excluded.error.contains("none of the selected services"))
  }

  @Test func watchExitsOnTerminationWithoutStoppingExistingServices() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.write("settings", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch: [{path: settings, action: restart}]
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    child.terminate()
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 0)
    #expect(fixture.calls.isEmpty)
  }

  @Test func syncRestartDoesNotStartAStoppedServiceWithoutSyncing() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record(
      "web-1", project: "watch-project", service: "web", oneOff: false, running: false)
    try fixture.write("settings", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch: [{path: settings, target: /app/settings, action: sync+restart}]
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("settings", "updated")
    try fixture.waitFor(child) { fixture.calls.contains("list") }
    child.terminate()
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(fixture.calls == ["list"])
  }

  @Test(arguments: ["sync+restart", "sync+exec"])
  func mixedReplicasSkipSyncFollowUpsButAllowIndependentWatchActions(action: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.record(
      "web-2", project: "watch-project", service: "web", oneOff: false, running: false)
    try fixture.record("api-1", project: "watch-project", service: "api", oneOff: false)
    try fixture.write("combined.txt", "initial")
    try fixture.write("plain.txt", "initial")
    try fixture.write("restart.txt", "initial")
    try fixture.write("guest/web-2/app/combined.txt", "initial")
    let hook = action == "sync+exec" ? ", exec: {command: [refresh]}" : ""
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - {path: combined.txt, target: /app/combined.txt, action: \(action)\(hook)}
              - {path: plain.txt, target: /app/plain.txt, action: sync}
              - {path: restart.txt, action: restart}
        api:
          image: alpine:3
          network_mode: none
          depends_on: {web: {condition: service_started, restart: true}}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("combined.txt", "partial update")
    try fixture.waitFor(child) {
      fixture.diagnostics.contains("cannot sync stopped replicas: web-2")
    }
    #expect(try fixture.read("guest/web-1/app/combined.txt") == "partial update")
    #expect(try fixture.read("guest/web-2/app/combined.txt") == "initial")

    try fixture.write("plain.txt", "independent sync")
    try fixture.waitFor(child) { fixture.calls.contains("copy web-1:/app/plain.txt") }
    #expect(
      fixture.calls.filter { $0 != "list" } == [
        "copy web-1:/app/combined.txt", "copy web-1:/app/plain.txt",
      ])

    try fixture.write("restart.txt", "independent restart")
    try fixture.waitFor(child) { fixture.calls.contains("start api-1") }
    let restart = fixture.calls.filter { $0.hasPrefix("kill ") || $0.hasPrefix("start ") }
    #expect(
      Set(restart) == [
        "kill TERM api-1", "kill TERM web-1", "start web-1", "start web-2", "start api-1",
      ])
    #expect(restart.suffix(2) == ["kill TERM api-1", "start api-1"])
    #expect(!fixture.calls.contains { $0.hasPrefix("hook ") })
  }

  @Test func dependencyRestartSkipsServiceWithAnIncompleteSyncInTheSameBatch() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.record("api-1", project: "watch-project", service: "api", oneOff: false)
    try fixture.record(
      "api-2", project: "watch-project", service: "api", oneOff: false, running: false)
    try fixture.write("change.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch: [{path: change.txt, target: /app/change.txt, action: sync+restart}]
        api:
          image: alpine:3
          network_mode: none
          depends_on: {web: {condition: service_started, restart: true}}
          develop:
            watch:
              - path: change.txt
                target: /app/change.txt
                action: sync+exec
                exec: {command: [refresh]}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("change.txt", "changed")
    try fixture.waitFor(child) { fixture.calls.contains("start web-1") }
    child.terminate()
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(fixture.diagnostics.contains("cannot sync stopped replicas: api-2"))
    #expect(
      fixture.calls.filter { $0 != "list" } == [
        "copy web-1:/app/change.txt", "copy api-1:/app/change.txt", "kill TERM web-1",
        "start web-1",
      ])
  }

  @Test func postSyncActionsSkipReplicasThatAppearDuringTransfer() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.record("web-2", project: "watch-project", service: "web", oneOff: false)
    let files = FileManager.default
    let records = fixture.directory.appendingPathComponent("records")
    try files.moveItem(
      at: records.appendingPathComponent("web-2.json"),
      to: fixture.directory.appendingPathComponent("pending-replica.json"))
    try fixture.write("change.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - {path: change.txt, target: /app/change.txt, action: sync+restart}
              - path: change.txt
                target: /app/change.txt
                action: sync+exec
                exec: {command: [refresh]}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("change.txt", "changed")
    try fixture.waitFor(child) { fixture.calls.contains("hook exec web-1 refresh") }
    child.terminate()
    try fixture.waitFor(child, allowExit: true) { !child.isRunning }
    #expect(
      fixture.calls.filter { $0 != "list" } == [
        "copy web-1:/app/change.txt", "kill TERM web-1", "start web-1", "hook exec web-1 refresh",
      ])
  }

  @Test func watchRejectsUnsafeRulesBeforeStartingServices() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.write("assets/file", "safe")
    let issues = [
      ("action: rebuild", "requires a build configuration"),
      ("action: sync\n        target: relative", "absolute container target"),
      (
        """
        action: sync+exec
                target: /app
                exec:
                  command: [reload]
                  privileged: true
        """, "privileged execution"
      ),
      ("action: sync\n        target: /data", "overlaps mount"),
    ]
    for (rule, error) in issues {
      try fixture.write(
        "compose.yaml",
        """
        services:
          web:
            image: alpine:3
            volumes: [./host:/data]
            develop:
              watch:
              - path: ./assets
                \(rule)
        """)
      for arguments in [["watch"], ["up", "--watch", "--dry-run"]] {
        let result = try fixture.invoke(arguments)
        #expect(result.status != 0)
        #expect(result.error.contains(error), Comment(rawValue: result.error))
        #expect(fixture.calls.isEmpty)
      }
    }
  }

  @Test func watchSyncsFilesAndDirectoriesCreatedAfterStartup() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("outside/existing.txt", "outside watch path")
    let generated = fixture.directory.appendingPathComponent("generated")
    try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(
      at: fixture.directory.appendingPathComponent("generated-link"), withDestinationURL: generated)
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch:
              - {path: later.txt, target: /file.txt, action: sync, initial_sync: true}
              - {path: generated-link/missing/assets, target: /assets, action: sync, initial_sync: true}
              - {path: linked-parent/existing.txt, target: /parent-link.txt, action: sync}
              - {path: linked-file.txt, target: /file-link.txt, action: sync}
      """)
    let preview = try fixture.invoke(["watch", "--no-up", "--dry-run"])
    #expect(preview.status == 0, Comment(rawValue: preview.error))
    #expect(preview.error.contains("[dry-run] watch web: \(fixture.directory.path)/later.txt"))
    #expect(
      preview.error.contains("[dry-run] watch web: \(generated.path)/missing/assets"))
    #expect(fixture.calls.isEmpty)

    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(fixture.calls.isEmpty)
    for (path, destination) in [
      ("linked-parent", "outside"), ("linked-file.txt", "outside/existing.txt"),
    ] {
      try FileManager.default.createSymbolicLink(
        at: fixture.directory.appendingPathComponent(path),
        withDestinationURL: fixture.directory.appendingPathComponent(destination))
    }
    try fixture.write("later.txt", "new file")
    try fixture.write("generated/missing/assets/nested/item.txt", "new directory entry")
    try fixture.waitFor(child) {
      fixture.calls.contains("copy web-1:/file.txt")
        && fixture.calls.contains("copy web-1:/assets/nested/item.txt")
    }
    #expect(try fixture.read("guest/web-1/file.txt") == "new file")
    #expect(try fixture.read("guest/web-1/assets/nested/item.txt") == "new directory entry")
    #expect(!fixture.calls.contains { $0.contains("-link.txt") })
    #expect(!fixture.diagnostics.contains("watch update for web failed"))

    for path in ["later.txt", "generated/missing/assets"] {
      try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(path))
    }
    try fixture.waitFor(child) {
      ["file.txt", "assets/nested/item.txt"].allSatisfy {
        !FileManager.default.fileExists(
          atPath: fixture.directory.appendingPathComponent("guest/web-1/\($0)").path)
      }
    }
  }

  @Test(arguments: [
    "create", "delete", "file-to-directory", "directory-to-file", "preserve-unrelated",
    "guest-symlink", "coalesced-directory-to-file", "coalesced-empty-directory-to-file",
  ])
  func watchSyncsDirectoryChanges(_ scenario: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let fm = FileManager.default
    let source = fixture.directory.appendingPathComponent("assets/entry")
    let destination = fixture.directory.appendingPathComponent("guest/web-1/app/entry")
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("assets/base.txt", "before")
    try fixture.write("guest/web-1/app/unrelated.txt", "keep")
    switch scenario {
    case "delete", "directory-to-file", "preserve-unrelated", "coalesced-directory-to-file":
      try fixture.write("assets/entry/sub/file.txt", "before")
      try fixture.write("guest/web-1/app/entry/sub/file.txt", "before")
      if scenario == "preserve-unrelated" {
        try fixture.write("guest/web-1/app/entry/.guest-only", "keep")
      }
    case "file-to-directory":
      try fixture.write("assets/entry", "before")
      try fixture.write("guest/web-1/app/entry", "before")
    case "coalesced-empty-directory-to-file":
      for directory in [source, destination] {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      }
    case "guest-symlink":
      try fixture.write("guest/web-1/app/elsewhere/existing.txt", "keep")
      try fm.createSymbolicLink(
        at: destination,
        withDestinationURL: destination.deletingLastPathComponent()
          .appendingPathComponent("elsewhere"))
    default: break
    }
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch:
              - {path: assets, target: /app, action: sync, ignore: [ignored]}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    switch scenario {
    case "create", "file-to-directory", "guest-symlink":
      if scenario == "file-to-directory" { try fm.removeItem(at: source) }
      try fm.createDirectory(
        at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
      try fm.createDirectory(
        at: source.deletingLastPathComponent().appendingPathComponent("ignored"),
        withIntermediateDirectories: false)
      if scenario == "guest-symlink" {
        try fixture.waitFor(child) { fixture.diagnostics.contains("watch refuses symbolic link") }
        #expect(
          try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        #expect(!fm.fileExists(atPath: destination.appendingPathComponent("sub").path))
        #expect(try fixture.read("guest/web-1/app/elsewhere/existing.txt") == "keep")
      } else {
        let nested = destination.appendingPathComponent("sub")
        try fixture.waitFor(child) {
          (try? nested.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
      }
      #expect(
        !fm.fileExists(
          atPath: destination.deletingLastPathComponent().appendingPathComponent("ignored").path))
    case "preserve-unrelated":
      try fm.removeItem(at: source)
      try fixture.waitFor(child) {
        !fm.fileExists(atPath: destination.appendingPathComponent("sub").path)
      }
      #expect(try fixture.read("guest/web-1/app/entry/.guest-only") == "keep")
    case "coalesced-directory-to-file", "coalesced-empty-directory-to-file":
      try fm.moveItem(at: source, to: fixture.directory.appendingPathComponent("former-entry"))
      try fixture.write("assets/entry", "after")
      try fixture.waitFor(child) { (try? fixture.read("guest/web-1/app/entry")) == "after" }
      try fixture.write("assets/entry", "later")
      try fixture.waitFor(child) { (try? fixture.read("guest/web-1/app/entry")) == "later" }
      #expect(!fixture.diagnostics.contains("watch update for web failed"))
    default:
      try fm.removeItem(at: source)
      try fixture.waitFor(child) { !fm.fileExists(atPath: destination.path) }
      if scenario == "directory-to-file" {
        try fixture.write("assets/entry", "after")
        try fixture.waitFor(child) { (try? fixture.read("guest/web-1/app/entry")) == "after" }
      }
    }
    #expect(try fixture.read("guest/web-1/app/unrelated.txt") == "keep")
  }

  @Test(arguments: ["unrelated", "ignored", "symlink"])
  func watchPreservesUntrackedGuestPathsDuringDirectoryReplacement(_ scenario: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let fm = FileManager.default
    let destination = "guest/web-1/app/entry"
    let conflict = scenario == "ignored" ? "ignored.txt" : ".guest-only"
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("assets/entry/sub/tracked.txt", "tracked")
    if scenario == "symlink" {
      let outside = fixture.directory.appendingPathComponent("outside")
      try fixture.write("outside/tracked.txt", "keep")
      try fm.createDirectory(
        at: fixture.directory.appendingPathComponent(destination), withIntermediateDirectories: true
      )
      try fm.createSymbolicLink(
        at: fixture.directory.appendingPathComponent("\(destination)/sub"),
        withDestinationURL: outside)
    } else {
      try fixture.write("\(destination)/sub/tracked.txt", "tracked")
      try fixture.write("\(destination)/sub/\(conflict)", "keep")
      if scenario == "ignored" { try fixture.write("assets/entry/sub/\(conflict)", "ignored") }
    }
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch:
              - {path: assets, target: /app, action: sync, ignore: ["**/ignored.txt"]}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fm.moveItem(
      at: fixture.directory.appendingPathComponent("assets/entry"),
      to: fixture.directory.appendingPathComponent("former-entry"))
    try fixture.write("assets/entry", "replacement")

    if scenario == "symlink" {
      try fixture.waitFor(child) { fixture.diagnostics.contains("watch refuses symbolic link") }
      #expect(try fixture.read("outside/tracked.txt") == "keep")
      #expect(
        try fixture.directory.appendingPathComponent("\(destination)/sub")
          .resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
      #expect(!fixture.calls.contains { $0.hasPrefix("copy ") })
    } else {
      try fixture.waitFor(child) {
        fixture.diagnostics.contains("watch destination is not a regular file")
      }
      #expect(try fixture.read("\(destination)/sub/\(conflict)") == "keep")
      #expect(!fixture.calls.contains { $0.hasPrefix("copy ") })
      try fm.removeItem(
        at: fixture.directory.appendingPathComponent("\(destination)/sub/\(conflict)"))
      try fixture.write("assets/entry", "retry")
      try fixture.waitFor(child) { (try? fixture.read(destination)) == "retry" }
    }
  }

  @Test func watchPreservesWritableMountRootWhenWatchedDirectoryIsDeleted() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let mount: Value = [
      "destination": "/data", "type": ["volume": ["name": "watch-project_data"]], "options": [],
    ]
    try fixture.record(
      "web-1", project: "watch-project", service: "web", oneOff: false,
      mounts: [mount], readOnly: true)
    let fm = FileManager.default
    let source = fixture.directory.appendingPathComponent("assets")
    let destination = fixture.directory.appendingPathComponent("guest/web-1/data")
    for directory in [source, destination] {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          read_only: true
          volumes: [data:/data]
          develop:
            watch:
              - {path: assets, target: /data, action: sync}
      volumes: {data: {}}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    let nested = destination.appendingPathComponent("empty")
    try fm.createDirectory(
      at: source.appendingPathComponent("empty"), withIntermediateDirectories: false)
    try fixture.waitFor(child) { fm.fileExists(atPath: nested.path) }
    try fm.removeItem(at: source)
    try fixture.waitFor(child) { !fm.fileExists(atPath: nested.path) }
    #expect(try destination.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    #expect(!fixture.diagnostics.contains("watch update for web failed"))
  }

  @Test func watchRestartsForEmptyDirectoryChangesAndSkipsIgnoredSubtrees() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("assets/existing.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch:
              - {path: assets, action: restart, ignore: [ignored]}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    let empty = fixture.directory.appendingPathComponent("assets/empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    try fixture.waitFor(child) { fixture.calls.contains("start web-1") }
    try FileManager.default.removeItem(at: empty)
    try fixture.waitFor(child) { fixture.calls.filter { $0 == "start web-1" }.count == 2 }
    try fixture.write("assets/ignored/subdir/ignored.txt", "ignore")
    _ = DispatchSemaphore(value: 0).wait(timeout: .now() + .milliseconds(1200))
    #expect(fixture.calls.filter { $0 == "start web-1" }.count == 2)
  }

  @Test(arguments: [true, false])
  func watchSyncsColonPathsAndRemovesRenamedFiles(onMountedVolume: Bool) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let mounted: Value = [
      "destination": "/data", "type": ["volume": ["name": "watch-project_data"]],
      "options": [],
    ]
    let target = onMountedVolume ? "/data/with:colon" : "/with:colon"
    let readOnly = onMountedVolume ? "read_only: true" : ""
    let mounts = onMountedVolume ? "volumes: [data:/data]" : ""
    let topLevel = onMountedVolume ? "volumes: {data: {}}" : ""
    try fixture.record(
      "web-1", project: "watch-project", service: "web", oneOff: false,
      mounts: onMountedVolume ? [mounted] : [], readOnly: onMountedVolume)
    try fixture.write("source:dir/original:name", "initial")
    try fixture.write("source:dir/ignored", "ignored")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          \(readOnly)
          \(mounts)
          develop:
            watch:
              - path: 'source:dir'
                target: '\(target)'
                action: sync
                initial_sync: true
                ignore: [ignored]
      \(topLevel)
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(try fixture.read("guest/web-1\(target)/original:name") == "initial")
    #expect(!fixture.calls.contains { $0.contains("/ignored") })

    try fixture.write("source:dir/original:name", "modified")
    try fixture.waitFor(child) {
      (try? fixture.read("guest/web-1\(target)/original:name")) == "modified"
    }
    let source = fixture.directory.appendingPathComponent("source:dir")
    try FileManager.default.moveItem(
      at: source.appendingPathComponent("original:name"),
      to: source.appendingPathComponent("new:name"))
    try fixture.waitFor(child) {
      fixture.calls.contains("copy web-1:\(target)/new:name")
    }
    #expect(try fixture.read("guest/web-1\(target)/new:name") == "modified")
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("guest/web-1\(target)/original:name").path)
    )
    #expect(!fixture.diagnostics.contains("watch update for web failed"))
  }

  @Test(arguments: ["/locked", "/unmounted"])
  func watchRejectsUnwritableTargetsOnReadOnlyServices(target: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          read_only: true
          volumes: [data:/locked:ro]
          develop:
            watch:
              - path: input
                target: '\(target)'
                action: sync
      volumes: {data: {}}
      """)
    let result = try fixture.invoke(["watch", "--no-up", "--dry-run"])
    #expect(result.status != 0)
    #expect(
      result.error.contains(
        target == "/locked" ? "overlaps mount" : "is on the read-only root filesystem"))
    #expect(fixture.calls.isEmpty)
  }

  @Test func watchSyncsSelectedReplicasWithFiltersAndRunsOneHookPerBatch() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    for service in ["web-1", "web-2", "web-oneoff", "other-1", "foreign-web", "native-web"] {
      try fixture.record(
        service, project: service == "foreign-web" ? "another" : "watch-project",
        service: service == "other-1" ? "other" : "web",
        oneOff: service == "web-oneoff", owned: service != "native-web")
    }
    try fixture.write("Dockerfile", "FROM alpine:3\n")
    try fixture.write(".dockerignore", "assets/context-*.txt\n")
    try fixture.write("assets/greeting.txt", "hello")
    try fixture.write("assets/context-secret.txt", "hidden by context")
    try fixture.write("assets/ignore/cache.txt", "hidden by rule")
    try fixture.write("assets/ignore/keep.txt", "re-included")
    try fixture.write("outside.txt", "symlink target")
    try FileManager.default.createSymbolicLink(
      at: fixture.directory.appendingPathComponent("assets/link.txt"),
      withDestinationURL: fixture.directory.appendingPathComponent("outside.txt"))
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          build: .
          develop:
            watch:
              - path: ./assets
                action: sync+exec
                target: /app
                initial_sync: true
                include: "**/*.txt"
                ignore: [ignore, '!ignore/keep.txt', '!context-secret.txt']
                exec:
                  command: [reload, "two words"]
                  user: app
                  working_dir: /app
                  environment:
                    MODE: test
        other:
          image: alpine:3
          develop:
            watch:
              - path: ./assets
                action: restart
      """)
    let child = try fixture.start(["watch", "--no-up", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(
      Set(fixture.calls.filter { $0.hasPrefix("copy ") }) == [
        "copy web-1:/app/greeting.txt", "copy web-2:/app/greeting.txt",
        "copy web-1:/app/ignore/keep.txt", "copy web-2:/app/ignore/keep.txt",
      ])
    #expect(!fixture.calls.contains(where: { $0.hasPrefix("hook ") }))
    try fixture.write("assets/greeting.txt", "changed")
    try fixture.waitFor(child) {
      fixture.calls.filter { $0.hasPrefix("hook ") }.count == 2
    }
    #expect(
      fixture.calls.contains(
        "hook exec --user app --workdir /app --env MODE=test web-1 reload two words"))
    #expect(
      fixture.calls.contains(
        "hook exec --user app --workdir /app --env MODE=test web-2 reload two words"))
    #expect(try fixture.read("guest/web-1/app/greeting.txt") == "changed")
    #expect(try fixture.read("guest/web-2/app/greeting.txt") == "changed")

    try FileManager.default.removeItem(
      at: fixture.directory.appendingPathComponent("assets/greeting.txt"))
    try fixture.waitFor(child) {
      fixture.calls.filter { $0.hasPrefix("hook ") }.count == 4
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("guest/web-1/app/greeting.txt").path))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("guest/web-2/app/greeting.txt").path))
    #expect(!fixture.calls.contains(where: { $0.contains("foreign") || $0.contains("oneoff") }))
  }

  @Test(arguments: [false, true])
  func watchSkipsUnreadableIgnoredDirectoriesWithNegationsElsewhere(dockerIgnore: Bool) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("Dockerfile", "FROM scratch")
    try fixture.write("assets/blocked/private.txt", "ignored directory")
    try fixture.write("assets/excluded/private.txt", "ignored file")
    try fixture.write("assets/excluded/allowed.txt", "re-included file")
    try fixture.write("assets/sentinel.txt", "first")
    let ruleIgnore = "ignore: [blocked, excluded, '!elsewhere/*.txt', '!excluded/allowed.txt']"
    if dockerIgnore {
      try fixture.write(
        "Dockerfile.dockerignore",
        "\u{FEFF}/assets/blocked\n/assets/excluded\n!assets/elsewhere/*.txt\n!/assets/excluded/allowed.txt\n"
      )
      try fixture.write(".dockerignore", "assets/sentinel.txt")
    }
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          build: .
          develop:
            watch:
              - path: assets
                action: sync
                target: /app
                initial_sync: true
                \(dockerIgnore ? "" : ruleIgnore)
      """)
    let files = FileManager.default
    let blocked = fixture.directory.appendingPathComponent("assets/blocked").path
    try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked) }

    let child = try fixture.start(["watch", "--no-up", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(
      fixture.calls.filter { $0.hasPrefix("copy ") } == [
        "copy web-1:/app/excluded/allowed.txt", "copy web-1:/app/sentinel.txt",
      ])

    let allowed = fixture.directory.appendingPathComponent("assets/excluded/allowed.txt")
    try files.removeItem(at: allowed)
    try fixture.write("assets/excluded/private.txt", "still ignored")
    try fixture.write("assets/sentinel.txt", "updated")
    try fixture.waitFor(child) { (try? fixture.read("guest/web-1/app/sentinel.txt")) == "updated" }
    #expect(
      !files.fileExists(atPath: fixture.directory.path + "/guest/web-1/app/excluded/allowed.txt"))
    #expect(
      !files.fileExists(atPath: fixture.directory.path + "/guest/web-1/app/excluded/private.txt"))
  }

  @Test func watchBatchesSuccessiveFileSavesAcrossPolls() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("assets/initial.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch:
              - {path: assets, target: /app, action: sync+exec, exec: {command: [refresh]}}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    let interval = DispatchSemaphore(value: 0)
    for index in 0..<8 {
      try fixture.write("assets/\(index).txt", "save \(index)")
      if index < 7 { _ = interval.wait(timeout: .now() + .milliseconds(150)) }
    }
    try fixture.waitFor(child) {
      fixture.calls.contains("copy web-1:/app/7.txt")
        && fixture.calls.last == "hook exec web-1 refresh"
    }
    #expect(fixture.calls.filter { $0 == "hook exec web-1 refresh" }.count == 1)
    for index in 0..<8 {
      #expect(try fixture.read("guest/web-1/app/\(index).txt") == "save \(index)")
    }
  }

  @Test func watchInitialSyncSkipsBuildAndComposeFilesAndNestedBindSources() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("Containerfile", "FROM scratch")
    try fixture.write(".dockerignore", "app.txt")
    try fixture.write("Containerfile.dockerignore", "filtered.txt")
    try fixture.write("filtered.txt", "excluded by Containerfile.dockerignore")
    try fixture.write("bind/nested.txt", "already accessible in the container")
    try fixture.write("app.txt", "sync this file")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          build: {context: ., dockerfile: Containerfile}
          volumes: [./bind:/host]
          develop:
            watch:
              - path: .
                action: sync
                target: /app
                initial_sync: true
                include: ["*.txt", "compose.yaml", Containerfile, bind]
      """)
    let child = try fixture.start(["watch", "--no-up", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(fixture.calls.filter { $0.hasPrefix("copy ") } == ["copy web-1:/app/app.txt"])

    try fixture.write("filtered.txt", "also excluded from subsequent sync")
    try fixture.write("app.txt", "new app content")
    try fixture.waitFor(child) {
      fixture.calls.filter { $0.hasPrefix("copy ") }.count == 2
    }
    #expect(try fixture.read("guest/web-1/app/app.txt") == "new app content")
    #expect(
      fixture.calls.filter { $0.hasPrefix("copy ") } == [
        "copy web-1:/app/app.txt", "copy web-1:/app/app.txt",
      ])
  }

  @Test func watchReadsDockerignoreOnlyForLocalBuildContexts() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let context = "github.com/example/remote"
    try fixture.write("\(context)/.dockerignore", "[\n")
    try fixture.write("\(context)/src/file.txt", "watched input")
    for local in [false, true] {
      try fixture.write(
        "compose.yaml",
        """
        services:
          web:
            image: alpine:3
            build: \(local ? "./" : "")\(context)
            develop:
              watch:
                - {path: \(context)/src, action: restart}
        """)
      let result = try fixture.invoke(["watch", "--dry-run", "--no-up", "web"])
      if local {
        #expect(result.status != 0)
        #expect(result.error.contains("invalid watch pattern"))
      } else {
        #expect(result.status == 0, Comment(rawValue: result.error))
        #expect(result.error.contains("[dry-run] watch web"))
      }
      #expect(fixture.calls.isEmpty)
    }
  }

  @Test func watchKeepsSharedTargetsAndTargetsWhoseSourcesBecomeSymlinks() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("assets/fallback.txt", "local content")
    try fixture.write("assets/folder/nested.txt", "local nested content")
    try fixture.write("assets/removed.txt", "removed later")
    try fixture.write("original.txt", "first")
    try fixture.write("replacement.txt", "second")
    try fixture.write(".git/private/config", "private metadata")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          develop:
            watch:
              - {path: assets, action: sync, target: /app, initial_sync: true}
              - {path: original.txt, action: sync, target: /shared.txt, initial_sync: true}
              - {path: replacement.txt, action: sync, target: /shared.txt, initial_sync: true}
              - {path: .git/private, action: sync, target: /metadata, initial_sync: true}
      """)
    let child = try fixture.start(["watch", "--no-up"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(!fixture.calls.contains("copy web-1:/metadata/config"))
    #expect(try fixture.read("guest/web-1/shared.txt") == "second")
    let files = FileManager.default
    let fallback = fixture.directory.appendingPathComponent("assets/fallback.txt")
    let link = fixture.directory.appendingPathComponent("outside-link")
    try files.createSymbolicLink(
      at: link, withDestinationURL: fixture.directory.appendingPathComponent("replacement.txt"))
    try #require(rename(link.path, fallback.path) == 0)
    let folder = fixture.directory.appendingPathComponent("assets/folder")
    try files.moveItem(at: folder, to: fixture.directory.appendingPathComponent("former-folder"))
    try files.createSymbolicLink(at: folder, withDestinationURL: fixture.directory)
    try files.removeItem(at: fixture.directory.appendingPathComponent("original.txt"))
    try files.removeItem(at: fixture.directory.appendingPathComponent("assets/removed.txt"))
    let removed = fixture.directory.appendingPathComponent("guest/web-1/app/removed.txt")
    try fixture.waitFor(child) { !files.fileExists(atPath: removed.path) }
    #expect(try fixture.read("guest/web-1/app/fallback.txt") == "local content")
    #expect(try fixture.read("guest/web-1/app/folder/nested.txt") == "local nested content")
    #expect(try fixture.read("guest/web-1/shared.txt") == "second")
  }

  @Test func watchHonorsAbsoluteFiltersDuringInitialSyncAndRenames() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("api-1", project: "watch-project", service: "api", oneOff: false)
    try fixture.record("other-1", project: "watch-project", service: "other", oneOff: false)
    let assets = fixture.directory.appendingPathComponent("assets")
    try fixture.write("assets/visible.txt", "visible")
    try fixture.write("assets/private/secret.txt", "ignored")
    try fixture.write("assets/private/allowed.txt", "re-included")
    try fixture.write("assets/anchored.txt", "included despite the absolute ignore")
    try fixture.write("assets/relative.txt", "ignored by the relative pattern")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          depends_on: [api]
        api:
          image: alpine:3
          develop:
            watch:
              - path: ./assets
                target: /app
                action: sync+exec
                initial_sync: true
                ignore: ['\(assets.path)/private', '!\(assets.path)/private/allowed.txt', '/anchored.txt', relative.txt]
                exec: {command: [refresh]}
              - path: ./assets
                target: /visible
                action: sync+exec
                initial_sync: true
                include: ['\(assets.path)/visible*.txt', '/anchored.txt']
                exec: {command: [reload]}
        other:
          image: alpine:3
          develop:
            watch:
              - {path: assets, target: /other, action: sync, initial_sync: true}
      """)
    let child = try fixture.start(["watch", "--no-up", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(
      fixture.calls.filter { $0 != "list" } == [
        "copy api-1:/app/anchored.txt", "copy api-1:/app/private/allowed.txt",
        "copy api-1:/app/visible.txt",
        "copy api-1:/visible/visible.txt",
      ])

    let renamed = assets.appendingPathComponent("visible-renamed.txt")
    let files = FileManager.default
    try files.moveItem(at: assets.appendingPathComponent("visible.txt"), to: renamed)
    try fixture.waitFor(child) { fixture.calls.contains("hook exec api-1 reload") }
    for target in ["app", "visible"] {
      #expect(try fixture.read("guest/api-1/\(target)/visible-renamed.txt") == "visible")
      #expect(
        !files.fileExists(
          atPath: fixture.directory.appendingPathComponent("guest/api-1/\(target)/visible.txt").path
        ))
    }

    try files.removeItem(at: renamed)
    try fixture.waitFor(child) {
      fixture.calls.filter { $0 == "hook exec api-1 reload" }.count == 2
    }
    for target in ["app", "visible"] {
      #expect(
        !files.fileExists(
          atPath: fixture.directory.appendingPathComponent(
            "guest/api-1/\(target)/visible-renamed.txt"
          )
          .path))
    }
    #expect(
      fixture.calls.filter { $0.hasPrefix("hook ") } == [
        "hook exec api-1 refresh", "hook exec api-1 reload",
        "hook exec api-1 refresh", "hook exec api-1 reload",
      ])
    #expect(!fixture.calls.contains { $0.contains("other-1") })
  }

  @Test func aBindMountedSourceOnlyTriggersActionsThatDoNotWrite() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("bound/settings.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          volumes: [./bound:/bound]
          develop:
            watch:
              - path: bound/settings.txt
                action: sync+exec
                target: /app/settings.txt
                initial_sync: true
                exec: {command: [reload]}
              - path: bound/settings.txt
                action: restart
      """)
    let child = try fixture.start(["watch", "--no-up", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(fixture.diagnostics.contains("already bind-mounted"))
    try fixture.write("bound/settings.txt", "changed")
    try fixture.waitFor(child) { fixture.calls.contains("start web-1") }
    #expect(fixture.calls.filter { $0 != "list" } == ["kill TERM web-1", "start web-1"])
    #expect(try fixture.read("bound/settings.txt") == "changed")
  }

  @Test(
    arguments: [
      ("restart", "flag"), ("restart", "environment"), ("restart", "overlap"),
      ("rebuild", "flag"), ("rebuild", "environment"), ("rebuild", "overlap"),
    ], [false, true])
  func watchHonorsParallelLimitOnReplicaStarts(
    _ scenario: (String, String), _ foreground: Bool
  ) throws {
    let (action, selection) = scenario
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureReplicaWatch(action, replicas: 2)
    let starts = try WatchReplicaStarts(in: fixture.directory)
    let parallel = selection == "overlap" ? "2" : "1"
    let flags = selection == "environment" ? [] : ["--parallel", parallel]
    let environment = selection == "environment" ? ["COMPOSE_PARALLEL_LIMIT": parallel] : [:]
    let child = try fixture.startWatchUpdate(
      flags, foreground: foreground, environment: environment)
    defer {
      starts.unblockAll()
      fixture.finishWatch(child)
    }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("src/index.txt", "trigger \(action)")

    let first = try #require(try starts.next(), Comment(rawValue: fixture.diagnostics))
    if selection != "overlap" {
      try #require(try starts.next(timeout: 1_000) == nil, "Replica starts overlapped")
      try starts.release(first)
    }
    let second = try #require(try starts.next(), Comment(rawValue: fixture.diagnostics))
    #expect(Set([first, second]) == [1, 2])
    if selection == "overlap" { try starts.release(first) }
    try starts.release(second)

    try fixture.waitFor(child) {
      fixture.calls.contains("start watch-project-web-1")
        && fixture.calls.contains("start watch-project-web-2")
        && fixture.diagnostics.contains(action == "rebuild" ? "web Rebuilt" : "web Restarted")
    }
    for replica in [1, 2] {
      let record = try Value.parseJSON(fixture.read("records/watch-project-web-\(replica).json"))
      #expect(record["status"]["state"].string == "running")
      let expected = action == "rebuild" ? WatchFixture.newDigest : WatchFixture.oldDigest
      #expect(record["configuration"]["image"]["descriptor"]["digest"].string == expected)
    }
    try fixture.expectWatchExit(child, status: foreground ? 130 : 0)
  }

  @Test(
    arguments: [
      (["--progress", "plain"], [String: String](), "plain"),
      ([], ["COMPOSE_PROGRESS": "json"], "rawjson"),
      ([], [:], "auto"),
    ], [false, true])
  func watchRebuildPassesProgressToTheNamedBuilder(
    _ scenario: ([String], [String: String], String), _ foreground: Bool
  ) throws {
    let (flags, defaults, expected) = scenario
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureReplicaWatch("rebuild", replicas: 1)
    try FileManager.default.createSymbolicLink(
      at: fixture.directory.appendingPathComponent("docker"),
      withDestinationURL: fixture.directory.appendingPathComponent("container"))
    var environment = defaults
    environment["BUILDX_BUILDER"] = "remote"
    try fixture.write("stdin", "unexpected inherited input\n")
    try fixture.write("stdout", "")
    let input = try FileHandle(forReadingFrom: fixture.directory.appendingPathComponent("stdin"))
    let output = try FileHandle(forWritingTo: fixture.directory.appendingPathComponent("stdout"))
    defer {
      try? input.close()
      try? output.close()
    }
    let child = try fixture.startWatchUpdate(
      flags, foreground: foreground, environment: environment, input: input, output: output)
    defer { fixture.finishWatch(child) }
    try fixture.waitFor(child) {
      fixture.diagnostics.contains("Watch enabled")
        || fixture.diagnostics.contains(#""text":"Watching""#)
    }
    try fixture.write("src/index.txt", "trigger a named build")

    try fixture.waitFor(child) {
      fixture.calls.contains("start watch-project-web-1")
        && (fixture.diagnostics.contains("web Rebuilt")
          || fixture.diagnostics.contains(#""text":"Rebuilt""#))
    }
    let bakeCalls = fixture.calls.filter { $0.hasPrefix("buildx\tbake\t") }
    try #require(bakeCalls.count == 1)
    let arguments = bakeCalls[0].split(separator: "\t").map(String.init)
    #expect(arguments.prefix(4) == ["buildx", "bake", "--builder", "remote"])
    let progress = try #require(arguments.firstIndex(of: "--progress"))
    #expect(arguments.dropFirst(progress + 1).first == expected)
    #expect(fixture.calls.contains("image load local/web:current"))
    let replacement = try Value.parseJSON(fixture.read("records/watch-project-web-1.json"))
    #expect(replacement["status"]["state"].string == "running")
    #expect(
      replacement["configuration"]["image"]["descriptor"]["digest"].string == WatchFixture.newDigest
    )
    try fixture.expectWatchExit(child, status: foreground ? 130 : 0)
    let stdout = try fixture.read("stdout")
    #expect(stdout.contains("fixture builder stdout"))
    #expect(fixture.diagnostics.contains("fixture builder stderr") == (expected != "rawjson"))
    #expect(!stdout.contains("fixture image load stdout"))
    #expect(!fixture.diagnostics.contains("fixture image load stderr"))
    let file = try #require(arguments.firstIndex(of: "--file"))
    let plan = try #require(arguments.dropFirst(file + 1).first)
    let workspace = URL(fileURLWithPath: plan).deletingLastPathComponent()
    #expect(!FileManager.default.fileExists(atPath: workspace.path))
  }

  @Test(arguments: [nil, "--prune=false", "--prune=true"] as [String?])
  func watchRebuildsOnlyTheChangedServiceAndKeepsFormerImageAliases(_ prune: String?) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureBuild()
    try fixture.storeImage("local/web:current", digest: WatchFixture.oldDigest, service: "web")
    try fixture.storeImage("local/web:previous", digest: WatchFixture.oldDigest, service: "web")
    try fixture.storeImage(
      "local/web:foreign", digest: WatchFixture.oldDigest, project: "other", service: "web")
    try fixture.storeImage("local/database:current", digest: WatchFixture.oldDigest, service: "db")
    try fixture.record(
      "watch-project-web-1", project: "watch-project", service: "web", oneOff: false,
      image: "local/web:current", digest: WatchFixture.oldDigest)
    try fixture.record(
      "foreign-web", project: "other", service: "web", oneOff: false,
      image: "local/web:foreign", digest: WatchFixture.oldDigest)
    try fixture.record("watch-project-db-1", project: "watch-project", service: "db", oneOff: false)
    let flags = ["watch", "--no-up"] + (prune.map { [$0] } ?? []) + ["web"]
    let dryRun = try fixture.invoke(["--dry-run"] + flags)
    #expect(dryRun.status == 0)
    #expect(dryRun.error.contains("prune former image") == (prune != "--prune=false"))
    let child = try fixture.start(flags)
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(fixture.calls.isEmpty)

    try fixture.write("src/index.txt", "new source")
    try fixture.waitFor(child) { fixture.calls.contains("start watch-project-web-1") }
    let inspection = "inspect local/web:current"
    let build =
      (prune == "--prune=false" ? [] : [inspection])
      + ["build local/web:current local/web:extra"]
    let replace = [
      "kill TERM watch-project-web-1", "delete watch-project-web-1",
      "create watch-project-web-1", "start watch-project-web-1",
    ]
    let changes = fixture.calls.filter {
      $0 != "list" && $0 != "image list"
        && !$0.hasPrefix("tag ")
        && !$0.contains("compose-watch.invalid")
    }
    #expect(changes.starts(with: build))
    #expect(Array(changes.suffix(replace.count)) == replace)
    let checked = changes.dropFirst(build.count).dropLast(replace.count)
    #expect(checked.sorted() == [inspection, "inspect local/web:extra"])
    let replaced = try Value.parseJSON(fixture.read("records/watch-project-web-1.json"))
    #expect(
      replaced["configuration"]["image"]["descriptor"]["digest"].string == WatchFixture.newDigest)
    for tag in ["local/web:current", "local/web:extra"] {
      let image = try fixture.read("images/\(tag).json")
      #expect(image.contains(WatchFixture.newDigest))
    }
    for tag in ["local/web:previous", "local/web:foreign", "local/database:current"] {
      #expect(try fixture.read("images/\(tag).json").contains(WatchFixture.oldDigest))
    }

    if prune != "--prune=false" {
      try fixture.waitFor(child) { fixture.calls.contains { $0.hasPrefix("image delete ") } }
      let alias = try fixture.temporaryImageReference()
      #expect(fixture.calls.filter { $0.hasPrefix("image delete ") } == ["image delete \(alias)"])
      #expect(
        !FileManager.default.fileExists(
          atPath: fixture.directory.appendingPathComponent("images/\(alias).json").path))
    } else {
      #expect(!fixture.calls.contains { $0.hasPrefix("tag ") || $0.hasPrefix("image ") })
    }
  }

  @Test(arguments: [
    "success", "build-failure", "retained-digest", "changed-alias", "stop-failure", "foreign",
  ])
  func watchPruneHandlesRebuildOutcomes(_ scenario: String) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureBuild()
    try fixture.storeImage(
      "local/web:current", digest: WatchFixture.oldDigest,
      project: scenario == "foreign" ? "another" : "watch-project", service: "web")
    try fixture.record(
      "watch-project-web-1", project: "watch-project", service: "web", oneOff: false,
      image: "local/web:current", digest: WatchFixture.oldDigest)
    switch scenario {
    case "build-failure": try fixture.write("fail-build", "")
    case "retained-digest": try fixture.write("next-digest", WatchFixture.oldDigest)
    case "changed-alias": try fixture.write("change-alias", WatchFixture.newDigest)
    case "stop-failure": try fixture.write("fail-stop", "")
    default: break
    }
    let child = try fixture.start(["watch", "--no-up", "--prune", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("src/index.txt", "trigger rebuild")
    switch scenario {
    case "foreign":
      try fixture.waitFor(child) { fixture.calls.contains("start watch-project-web-1") }
      #expect(!fixture.calls.contains { $0.hasPrefix("tag ") || $0.hasPrefix("image delete ") })
    case "changed-alias", "stop-failure":
      try fixture.waitFor(child) {
        fixture.diagnostics.contains("changed during rebuild")
          || fixture.diagnostics.contains("because a container may use it")
      }
      let alias = try fixture.temporaryImageReference()
      #expect(!fixture.calls.contains { $0.hasPrefix("image delete ") })
      let aliasDigest =
        scenario == "changed-alias" ? WatchFixture.newDigest : WatchFixture.oldDigest
      #expect(try fixture.read("images/\(alias).json").contains(aliasDigest))
    default:
      try fixture.waitFor(child) { fixture.calls.contains { $0.hasPrefix("image delete ") } }
      let alias = try fixture.temporaryImageReference()
      #expect(fixture.calls.filter { $0.hasPrefix("image delete ") } == ["image delete \(alias)"])
      let primaryDigest = scenario == "success" ? WatchFixture.newDigest : WatchFixture.oldDigest
      #expect(try fixture.read("images/local/web:current.json").contains(primaryDigest))
      if scenario == "build-failure" {
        #expect(!fixture.calls.contains("kill TERM watch-project-web-1"))
      }
    }
  }

  @Test func watchRebuildFailsBeforeChangingTheImageWhenTheContainerNameIsForeign() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureBuild()
    try fixture.storeImage("local/web:current", digest: WatchFixture.oldDigest, service: "web")
    try fixture.record(
      "watch-project-web-1", project: "foreign", service: "web", oneOff: false,
      image: "local/web:current", digest: WatchFixture.oldDigest)
    let original = try fixture.read("records/watch-project-web-1.json")
    let child = try fixture.start(["watch", "--no-up", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }

    try fixture.write("src/index.txt", "new source")
    try fixture.waitFor(child) {
      fixture.diagnostics.contains(
        "watch update for web failed: container name watch-project-web-1 is already in use")
    }
    #expect(fixture.calls == ["list"])
    #expect(try fixture.read("records/watch-project-web-1.json") == original)
    #expect(try fixture.read("images/local/web:current.json").contains(WatchFixture.oldDigest))
  }

  @Test func watchStartupDoesNotForceBuildDependenciesWithoutDevelopRules() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureBuild()
    try fixture.storeImage("local/database:current", digest: WatchFixture.oldDigest, service: "db")
    let child = try fixture.start(["watch", "--quiet", "web"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(
      fixture.calls.filter { $0.hasPrefix("build ") } == ["build local/web:current local/web:extra"]
    )
    #expect(fixture.calls.contains("start watch-project-db-1"))
    #expect(fixture.calls.contains("start watch-project-web-1"))
    #expect(try fixture.read("images/local/database:current.json").contains(WatchFixture.oldDigest))
  }

  @Test func aFailedWatchBuildWaitsForTheNextChangeToThatService() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.configureBuild()
    try fixture.write("fail-build", "")
    try fixture.record(
      "watch-project-web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.record(
      "watch-project-api-1", project: "watch-project", service: "api", oneOff: false)
    let child = try fixture.start(["watch", "--no-up", "web", "api"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("src/index.txt", "first change")
    try fixture.waitFor(child) {
      fixture.diagnostics.contains("watch update for web failed: container build failed")
    }
    #expect(!fixture.calls.contains("kill TERM watch-project-web-1"))
    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("fail-build"))
    try fixture.write("api.txt", "restart API")
    try fixture.waitFor(child) { fixture.calls.contains("start watch-project-api-1") }
    #expect(fixture.calls.filter { $0.hasPrefix("build ") }.count == 1)
    #expect(!fixture.calls.contains("kill TERM watch-project-web-1"))
    try fixture.write("src/index.txt", "second change")
    try fixture.waitFor(child) { fixture.calls.contains("start watch-project-web-1") }
    #expect(fixture.calls.filter { $0.hasPrefix("build ") }.count == 2)
  }

  @Test func watchSyncsTheLatestFileOnceWhenItChangesDuringARebuild() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record(
      "watch-project-web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.write("Dockerfile", "FROM scratch")
    try fixture.write("src/artifact.txt", "original")
    try fixture.write("assets/settings.txt", "original")
    try fixture.write("watch-build-replacement", "during rebuild")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: local/web:current
          build: .
          network_mode: none
          develop:
            watch:
              - {path: src, action: rebuild}
              - {path: assets, target: /app, action: sync+exec, exec: {command: [refresh]}}
      """)
    let child = try fixture.start(["watch", "--no-up", "--prune=false"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("src/artifact.txt", "trigger rebuild")
    try fixture.write("assets/settings.txt", "before rebuild")
    try fixture.waitFor(child) { fixture.calls.contains("hook exec watch-project-web-1 refresh") }
    _ = DispatchSemaphore(value: 0).wait(timeout: .now() + .milliseconds(1200))
    #expect(try fixture.read("guest/watch-project-web-1/app/settings.txt") == "during rebuild")
    #expect(fixture.calls.filter { $0 == "copy watch-project-web-1:/app/settings.txt" }.count == 1)
    #expect(fixture.calls.filter { $0 == "hook exec watch-project-web-1 refresh" }.count == 1)
  }

  @Test func oneChangeSyncsAllServicesBeforeRestartingEachDependentOnce() throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    for name in ["web", "api"] {
      try fixture.record("\(name)-1", project: "watch-project", service: name, oneOff: false)
    }
    try fixture.write("config.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - {path: config.txt, action: sync+restart, target: /app/web.txt}
        api:
          image: alpine:3
          network_mode: none
          depends_on:
            web: {condition: service_started, restart: true}
          develop:
            watch:
              - {path: config.txt, action: sync+restart, target: /app/api.txt}
              - {path: config.txt, action: sync+exec, target: /app/api.txt, exec: {command: [refresh]}}
      """)
    let child = try fixture.start(["watch", "--no-up", "web", "api"])
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    try fixture.write("config.txt", "changed")
    try fixture.waitFor(child) { fixture.calls.contains { $0.hasPrefix("hook ") } }
    let events = fixture.calls.filter { $0 != "list" }
    #expect(
      Array(events.dropLast()) == [
        "copy web-1:/app/web.txt", "copy api-1:/app/api.txt", "kill TERM web-1", "start web-1",
        "kill TERM api-1", "start api-1",
      ])
    #expect(events.last?.contains("refresh") == true)
  }

  @Test(arguments: [true, false])
  func watchCopiesBeforeRestartingTheServiceAndSelectedRestartDependents(all: Bool) throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    try fixture.record("web-1", project: "watch-project", service: "web", oneOff: false)
    try fixture.record("api-1", project: "watch-project", service: "api", oneOff: false)
    try fixture.write("config.txt", "initial")
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - path: config.txt
                target: /app/settings.txt
                action: sync+restart
        api:
          image: alpine:3
          network_mode: none
          depends_on:
            web:
              condition: service_started
              restart: true
      """)
    let child = try fixture.start(["watch", "--no-up"] + (all ? [] : ["web"]))
    defer { fixture.stop(child) }
    try fixture.waitFor(child) { fixture.diagnostics.contains("Watch enabled") }
    #expect(fixture.calls.isEmpty)
    try fixture.write("config.txt", "next")
    try fixture.waitFor(child) { fixture.calls.contains(all ? "start api-1" : "start web-1") }
    #expect(try fixture.read("guest/web-1/app/settings.txt") == "next")
    #expect(
      fixture.calls.filter { $0 != "list" }
        == ["copy web-1:/app/settings.txt"]
        + (all
          ? ["kill TERM web-1", "start web-1", "kill TERM api-1", "start api-1"]
          : [
            "kill TERM web-1", "start web-1",
          ]))
  }
}

private struct WatchReplicaStarts {
  private let entered: FileHandle
  private let gates: [Int: FileHandle]

  init(in directory: URL) throws {
    func fifo(_ name: String) throws -> FileHandle {
      let path = directory.appendingPathComponent(name).path
      try #require(mkfifo(path, 0o600) == 0)
      let fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
      try #require(fd >= 0)
      return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    gates = [1: try fifo("watch-start-1"), 2: try fifo("watch-start-2")]
    entered = try fifo("watch-started")
  }

  func next(timeout: Int32 = 10_000) throws -> Int? {
    var descriptor = pollfd(fd: entered.fileDescriptor, events: Int16(POLLIN), revents: 0)
    let result = poll(&descriptor, 1, timeout)
    try #require(result >= 0)
    guard result > 0 else { return nil }
    let data = try #require(try entered.read(upToCount: 1))
    let replica = try #require(Int(String(decoding: data, as: UTF8.self)))
    return replica
  }

  func release(_ replica: Int) throws {
    let gate = try #require(gates[replica])
    try gate.write(contentsOf: Data("start\n".utf8))
  }

  func unblockAll() {
    for gate in gates.values {
      try? gate.write(contentsOf: Data("teardown\n".utf8))
    }
  }
}

private struct WatchFixture {
  static let oldDigest = "sha256:" + String(repeating: "1", count: 64)
  static let newDigest = "sha256:" + String(repeating: "2", count: 64)

  let directory: URL
  private let executable: URL

  init() throws {
    let files = FileManager.default
    executable = try composeExecutable()
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    try write("container", Self.stub)
    try write("next-digest", Self.newDigest)
    try files.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("container").path)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ path: String, _ content: String) throws {
    let file = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: file, options: .atomic)
  }

  func read(_ path: String) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8)
  }

  func configureForegroundWatch(_ action: String, stopGracePeriod: String? = nil) throws {
    try storeImage("local/web:current", digest: Self.oldDigest, service: "web")
    try record(
      "watch-project-unrelated-1", project: "watch-project", service: "unrelated", oneOff: false)
    try write("foreground-watch", "")
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("scratch"), withIntermediateDirectories: true)
    try write("watched/index.txt", "initial")
    if action == "rebuild" { try write("Dockerfile", "FROM scratch\n") }
    let target = action == "sync" ? ", target: /work" : ""
    try write(
      "compose.yaml",
      """
      services:
        web:
          image: local/web:current
          pull_policy: never
          network_mode: none
          \(stopGracePeriod.map { "stop_grace_period: \($0)" } ?? "")
          \(action == "rebuild" ? "build: ." : "")
          develop:
            watch: [{action: \(action), path: ./watched\(target)}]
        task: {image: 'local/web:current', pull_policy: never, network_mode: none}
        unrelated: {image: 'local/web:current', pull_policy: never, network_mode: none}
      """)
  }

  func startForegroundWatch(_ options: [String], services: [String]) throws -> Process {
    let noAttach = services.flatMap { ["--no-attach", $0] }
    return try start(
      ["--progress", "plain", "up", "--watch"] + options + noAttach + services,
      environment: ["TMPDIR": directory.appendingPathComponent("scratch").path])
  }

  enum RestartRace: String {
    case interrupt, naturalExit
  }

  var watchedRestartGate: URL { directory.appendingPathComponent("watch-restart-gate") }

  func configureWatchedRestart(_ race: RestartRace) throws {
    try configureForegroundWatch("restart", stopGracePeriod: "30s")
    try write("watch-restart-mode", race.rawValue)
    try write(
      "watch-restart.pl",
      #"""
      use strict;
      use warnings;
      use Fcntl qw(LOCK_EX O_NONBLOCK O_RDWR);
      use JSON::PP qw(decode_json);

      alarm 30;
      my ($operation, $id) = ($ARGV[0], $ARGV[-1]);
      my $signal = $operation eq 'kill' ? $ARGV[2] : 'TERM';
      open my $requests, '>>', 'watch-restart-requests' or die "requests: $!";
      print $requests "$$\n";
      close $requests or die "requests: $!";
      open my $lock, '>>', 'watch-restart-lock' or die "runtime lock: $!";
      flock($lock, LOCK_EX) or die "runtime lock: $!";
      open my $mode_file, '<', 'watch-restart-mode' or die "mode: $!";
      my $mode = <$mode_file>;
      if ($signal eq 'TERM' && !-e 'watch-restart-entered') {
        open my $entered, '>', 'watch-restart-entered' or die "entered: $!";
        close $entered or die "entered: $!";
        if ($operation eq 'stop' || $mode eq 'naturalExit') {
          sysopen my $gate, 'watch-restart-gate', O_RDWR or die "restart gate: $!";
          defined scalar <$gate> or die "read restart gate: $!";
        }
      }
      open my $record, '<', "records/$id.json" or die "record: $!";
      my $state = decode_json(do { local $/; <$record> })->{status}{state};
      exit($operation eq 'kill' ? 1 : 0) if $state ne 'running';
      exit 0 if $signal eq 'TERM' && $mode eq 'interrupt' && $operation eq 'kill';

      open my $start, '<', "records/$id.start" or die "start count: $!";
      chomp(my $count = <$start>);
      sysopen my $run, "records/$id.$count.exit", O_RDWR | O_NONBLOCK or die "run gate: $!";
      print $run $signal eq 'KILL' ? "137\n" : "143\n";
      close $run or die "run gate: $!";
      """#)
    try #require(mkfifo(watchedRestartGate.path, 0o600) == 0)
  }

  func beginWatchedRestart(_ child: Process) throws {
    try waitFor(child) {
      diagnostics.contains("Watch enabled") && watchReady("web", start: 1)
    }
    try write("watched/index.txt", "restart web")
    let entered = directory.appendingPathComponent("watch-restart-entered")
    try waitFor(child) { FileManager.default.fileExists(atPath: entered.path) }
  }

  func serviceRuntime(_ service: String) -> URL {
    directory.appendingPathComponent(
      "Library/Application Support/container-compose/files/\(digest("watch-project"))/\(digest("watch-project-\(service)-1"))"
    )
  }

  func createUnsupervisedWeb() throws {
    let created = try invoke(["create", "web"])
    try #require(created.status == 0, Comment(rawValue: created.error))
    try FileManager.default.removeItem(
      at: serviceRuntime("web").appendingPathComponent("service.json"))
  }

  func watchState(_ service: String) -> String? {
    guard
      let record = try? Data(
        contentsOf: directory.appendingPathComponent(
          "records/watch-project-\(service)-1.json")),
      let json = try? JSONDecoder().decode(Value.self, from: record)
    else { return nil }
    return json["status"]["state"].string
  }

  func watchReady(_ service: String, start: Int) -> Bool {
    FileManager.default.fileExists(
      atPath: directory.appendingPathComponent("records/watch-project-\(service)-1.\(start).ready")
        .path)
  }

  func runningWatchPID(_ service: String, start: Int) throws -> pid_t {
    let output = try read("records/watch-project-\(service)-1.\(start).ready")
    let pid = try #require(pid_t(output.trimmingCharacters(in: .whitespacesAndNewlines)))
    try #require(pid > 1 && kill(pid, 0) == 0)
    return pid
  }

  func releaseWatchService(_ service: String, with status: Int32, start: Int = 1) throws {
    let url = directory.appendingPathComponent("records/watch-project-\(service)-1.\(start).exit")
    let fd = open(url.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    try #require(fd >= 0)
    let gate = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try gate.write(contentsOf: Data("\(status)\n".utf8))
    try gate.close()
  }

  func workersExited(_ workers: [pid_t]) -> Bool {
    workers.allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
  }

  func finishForegroundWatch(_ child: Process) {
    stop(child)
    closeFixturePipe(watchedRestartGate)
    let records = directory.appendingPathComponent("records")
    let paths = (try? FileManager.default.contentsOfDirectory(atPath: records.path)) ?? []
    for path in paths where path.hasSuffix(".exit") {
      closeFixturePipe(records.appendingPathComponent(path))
    }
    let attached = paths.filter { $0.hasSuffix(".ready") }.compactMap {
      (try? read("records/\($0)")).flatMap {
        pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines))
      }
    }
    let requests = (try? read("watch-restart-requests")) ?? ""
    let workers = attached + requests.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
    do {
      try waitFor(child, allowExit: true) { workersExited(workers) }
    } catch {
      Issue.record(error)
    }
    let scratch = directory.appendingPathComponent("scratch")
    #expect((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) == [])
  }

  func prepareBlockedWatchWorker() throws -> URL {
    try write(
      "watch-worker.pl",
      #"""
      use strict;
      use warnings;
      use Errno qw(EINTR);
      use Fcntl qw(O_RDWR);
      use IO::Socket::INET;

      pipe(my $port_in, my $port_out) or die "pipe: $!";
      my $listener = fork // die "fork: $!";
      if ($listener) {
        close $port_out;
        my $interrupted = 0;
        $SIG{INT} = $SIG{TERM} = sub { $interrupted = 1; };
        $SIG{ALRM} = sub { kill 'KILL', $listener; };
        alarm 25;
        if (defined(my $port = <$port_in>)) {
          chomp $port;
          open my $ready, '>', 'watch-worker-ready.new' or die "ready: $!";
          print $ready join(' ', $port, $$, $listener), "\n";
          close $ready or die "close: $!";
          rename 'watch-worker-ready.new', 'watch-worker-ready' or die "rename: $!";
        }
        while (waitpid($listener, 0) < 0) {
          die "waitpid: $!" unless $! == EINTR;
        }
        exit($interrupted ? 143 : 125);
      }
      close $port_in;
      alarm 20;
      sysopen my $gate, 'watch-worker-gate', O_RDWR or die "gate: $!";
      my $socket = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1
      ) or die "listen: $!";
      print $port_out $socket->sockport(), "\n";
      close $port_out or die "port: $!";
      scalar <$gate>;
      """#)
    let gate = directory.appendingPathComponent("watch-worker-gate")
    try #require(mkfifo(gate.path, 0o600) == 0)
    return gate
  }

  func configureBuild() throws {
    try write("Dockerfile", "FROM scratch")
    try write("src/index.txt", "initial")
    try write("api.txt", "initial")
    try write(
      "compose.yaml",
      """
      services:
        web:
          image: local/web:current
          build: {context: ., tags: ["local/web:extra"]}
          network_mode: none
          depends_on: [db]
          develop:
            watch:
              - {path: src, action: rebuild}
              - {path: src/index.txt, action: rebuild}
        db:
          image: local/database:current
          build: .
          network_mode: none
        api:
          image: alpine:3
          network_mode: none
          develop:
            watch: [{path: api.txt, action: restart}]
      """)
  }

  func configureReplicaWatch(_ action: String, replicas: Int) throws {
    let image = "local/web:current"
    try storeImage(image, digest: Self.oldDigest, service: "web")
    for replica in 1...replicas {
      try record(
        "watch-project-web-\(replica)", project: "watch-project", service: "web", oneOff: false,
        image: image, digest: Self.oldDigest, index: replica)
    }
    try write("src/index.txt", "initial")
    if action == "rebuild" { try write("Dockerfile", "FROM scratch\n") }
    try write(
      "compose.yaml",
      """
      services:
        web:
          image: \(image)
          \(action == "rebuild" ? "build: ." : "")
          network_mode: none
          deploy: {replicas: \(replicas)}
          develop:
            watch: [{path: src, action: \(action)}]
      """)
  }

  func storeImage(
    _ reference: String, digest: String, project: String = "watch-project", service: String
  ) throws {
    let image: Value = [
      "configuration": [
        "name": .string(reference), "descriptor": ["digest": .string(digest)],
      ],
      "variants": [
        [
          "platform": ["os": "linux", "architecture": "arm64"],
          "config": [
            "config": [
              "Labels": [Label.project: .string(project), Label.service: .string(service)]
            ]
          ],
        ]
      ],
    ]
    try write("images/\(reference).json", image.json())
  }

  func record(
    _ id: String, project: String, service: String, oneOff: Bool, image: String = "",
    digest: String = "", mounts: [Value] = [], readOnly: Bool = false, running: Bool = true,
    owned: Bool = true, index: Int? = nil
  ) throws {
    var labels: Object = [
      Label.project: .string(project), Label.service: .string(service),
      Label.oneOff: .string(oneOff ? "True" : "False"),
    ]
    if owned { labels[Label.hash] = "watch-fixture" }
    if let index { labels[Label.number] = .string(String(index)) }
    let record: Value = [
      "id": .string(id), "status": ["state": .string(running ? "running" : "stopped")],
      "configuration": [
        "image": ["reference": .string(image), "descriptor": ["digest": .string(digest)]],
        "mounts": .array(mounts), "readOnly": .bool(readOnly),
        "labels": .object(labels),
      ],
    ]
    try write("records/\(id).json", record.json())
  }

  func temporaryImageReference() throws -> String {
    let tag = try #require(calls.first { $0.hasPrefix("tag local/web:current ") })
    return try String(#require(tag.split(separator: " ").last))
  }

  var diagnostics: String { (try? read("diagnostic")) ?? "" }
  var calls: [String] { ((try? read("calls")) ?? "").split(separator: "\n").map(String.init) }

  func startWatchUpdate(
    _ flags: [String], foreground: Bool, environment: [String: String],
    input: FileHandle = .nullDevice, output: FileHandle = .nullDevice
  ) throws -> Process {
    let command =
      foreground
      ? ["up", "--watch", "--no-recreate", "--no-attach", "web", "web"]
      : ["watch", "--no-up", "--prune=false", "web"]
    return try start(flags + command, environment: environment, input: input, output: output)
  }

  func start(
    _ arguments: [String], environment: [String: String] = [:],
    input: FileHandle = .nullDevice, output: FileHandle = .nullDevice
  ) throws -> Process {
    let child = Process()
    child.executableURL = executable
    child.arguments = ["--project-name", "watch-project"] + arguments
    child.currentDirectoryURL = directory
    child.environment = environment.merging([
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/bin:/usr/bin",
    ]) { _, fixture in fixture }
    try write("diagnostic", "")
    let diagnostic = try FileHandle(forWritingTo: directory.appendingPathComponent("diagnostic"))
    defer { try? diagnostic.close() }
    child.standardInput = input
    child.standardOutput = output
    child.standardError = diagnostic
    try child.run()
    return child
  }

  func stop(_ child: Process) {
    if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
    child.waitUntilExit()
  }

  func expectWatchExit(_ child: Process, status: Int32) throws {
    try #require(child.isRunning, Comment(rawValue: diagnostics))
    child.terminate()
    try waitFor(child, allowExit: true) { !child.isRunning }
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == status, Comment(rawValue: diagnostics))
  }

  func finishWatch(_ child: Process) {
    if child.isRunning {
      child.terminate()
      try? waitFor(child, allowExit: true) { !child.isRunning }
    }
    stop(child)
  }

  func invoke(_ arguments: [String]) throws -> (status: Int32, error: String) {
    let child = try start(arguments)
    defer { stop(child) }
    try waitFor(child, allowExit: true) { !child.isRunning }
    return (child.terminationStatus, diagnostics)
  }

  func waitFor(
    _ child: Process, allowExit: Bool = false, line: Int = #line, until condition: () -> Bool
  ) throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(10)
    let poll = DispatchSemaphore(value: 0)
    while !condition() {
      try #require(allowExit || child.isRunning, Comment(rawValue: "Line \(line): \(diagnostics)"))
      try #require(clock.now < deadline, Comment(rawValue: "Line \(line): \(diagnostics)"))
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    }
  }

  private static let stub = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    if [ -f block-watch-operation ] && [ "$1" = "$(cat block-watch-operation)" ]; then
      exec /usr/bin/perl watch-worker.pl
    fi
    if [ -f watch-restart-mode ]; then
      case "$1" in stop|kill) exec /usr/bin/perl watch-restart.pl "$@" ;; esac
    fi
    set_watch_state() {
      sed -E "s/\"state\":\"[a-z]+\"/\"state\":\"$2\"/" "$1" >"$1.$$.new"
      mv "$1.$$.new" "$1"
    }
    stop_watch_run() {
      set_watch_state "records/$1.json" stopped
      if [ -f "records/$1.start" ]; then
        count=$(cat "records/$1.start")
        gate="records/$1.$count.exit"
        if [ -p "$gate" ]; then
          exec 7<>"$gate"
          printf 'stopped\n' >&7
        fi
      fi
    }
    store_built_image() {
      mkdir -p "$(dirname "images/$1.json")"
      printf '{"configuration":{"name":"%s","descriptor":{"digest":"%s"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"config":{"config":{"Labels":{"com.docker.compose.project":"%s","com.docker.compose.service":"%s"}}}}]}\n' "$1" "$2" "$3" "$4" >"images/$1.json"
    }
    case "$1" in
      list)
        if [ -f block-inventory-once ] && mv block-inventory-once inventory-blocked 2>/dev/null; then
          exec /usr/bin/perl watch-worker.pl
        fi
        printf 'list\n' >> calls
        printf '['
        comma=
        for file in records/*.json; do
          [ -f "$file" ] || continue
          printf '%s' "$comma"
          cat "$file"
          comma=,
        done
        printf ']\n'
        ;;
      cp)
        id="${3%%:*}"
        dest="${3#*:}"
        mkdir -p "guest/$id$(dirname "$dest")"
        cp "$2" "guest/$id$dest"
        printf 'copy %s\n' "$3" >> calls
        if [ -f pending-replica.json ]; then
          mv pending-replica.json records/web-2.json
        fi
        ;;
      exec)
        if [ "$2" = --interactive ]; then
          id="$5"
          dest="${10}"
          mkdir -p "guest/$id$(dirname "$dest")"
          cat > "guest/$id$dest"
          printf 'copy %s:%s\n' "$id" "$dest" >> calls
        elif [ "$3" = sh ]; then
          guest="$(pwd -P)/guest/$2"
          script="$5"
          shift 6
          count=$#
          while [ "$count" -gt 0 ]; do
            path="$1"
            shift
            set -- "$@" "$guest$path"
            count=$((count - 1))
          done
          exec /bin/sh -c "$script" watch "$@"
        else
          printf 'hook %s\n' "$*" >> calls
        fi
        ;;
      build)
        tags=
        owner= service=
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --tag) tags="$tags $2"; shift ;;
            --label)
              case "$2" in
                com.docker.compose.project=*) owner="${2#*=}" ;;
                com.docker.compose.service=*) service="${2#*=}" ;;
              esac
              shift ;;
          esac
          shift
        done
        printf 'build%s\n' "$tags" >> calls
        [ ! -f fail-build ] || exit 24
        if [ -f watch-build-replacement ]; then
          mv watch-build-replacement assets/settings.txt
        fi
        digest=$(cat next-digest)
        if [ -f change-alias ]; then
          replacement=$(cat change-alias)
          for alias in images/compose-watch.invalid/*.json; do
            [ -f "$alias" ] || continue
            sed -E "s/sha256:[a-f0-9]{64}/$replacement/" "$alias" >"$alias.new"
            mv "$alias.new" "$alias"
          done
        fi
        for tag in $tags; do
          store_built_image "$tag" "$digest" "$owner" "$service"
        done
        ;;
      buildx)
        [ "$2" = bake ] || exit 64
        input=$(cat)
        [ -z "$input" ] || exit 65
        printf 'fixture builder stdout\n'
        printf 'fixture builder stderr\n' >&2
        {
          printf '%s' "$1"
          shift
          for arg do printf '\t%s' "$arg"; done
          printf '\n'
        } >>calls
        while [ "$1" != --file ]; do shift; done
        tarball=$(plutil -extract target.web.output.0.dest raw -o - "$2")
        tag=$(plutil -extract target.web.tags.0 raw -o - "$2")
        printf '%s\n' "$tag" >"$tarball"
        ;;
      image)
        case "$2" in
          load)
            [ "$3" = --input ] || exit 64
            input=$(cat)
            [ -z "$input" ] || exit 65
            printf 'fixture image load stdout\n'
            printf 'fixture image load stderr\n' >&2
            tag=$(cat "$4")
            printf 'image load %s\n' "$tag" >> calls
            store_built_image "$tag" "$(cat next-digest)" watch-project web
            ;;
          inspect)
            printf 'inspect %s\n' "$3" >> calls
            if [ -f block-alias-inspection ] && [ -f "images/$3.json" ]; then
              case "$3" in compose-watch.invalid/*) exec /usr/bin/perl watch-worker.pl ;; esac
            fi
            if [ ! -f "images/$3.json" ]; then
              printf 'Error: image not found: %s\n' "$3" >&2
              exit 1
            fi
            printf '['
            cat "images/$3.json"
            printf ']\n'
            ;;
          tag)
            printf 'tag %s %s\n' "$4" "$5" >> calls
            mkdir -p "$(dirname "images/$5.json")"
            sed -E "s|\"name\":\"[^\"]*\"|\"name\":\"$5\"|" "images/$4.json" >"images/$5.json"
            ;;
          list)
            printf 'image list\n' >> calls
            printf '['
            comma=
            for image in images/*/*.json; do
              [ -f "$image" ] || continue
              printf '%s' "$comma"
              cat "$image"
              comma=,
            done
            printf ']\n'
            ;;
          delete)
            rm "images/$4.json"
            printf 'image delete %s\n' "$4" >> calls
            ;;
          *) printf '%s\n' "$*" >> calls; exit 64 ;;
        esac
        ;;
      create)
        name= labels= image= separator=
        shift
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --name) name="$2"; shift ;;
            --label)
              labels="$labels$separator\"${2%%=*}\":\"${2#*=}\""
              separator=,
              shift ;;
            local/*:*) image="$1"; break ;;
          esac
          shift
        done
        [ -n "$name" ] && [ -n "$image" ] || exit 65
        digest=$(sed -E 's/.*"digest":"([^"]*)".*/\1/' "images/$image.json")
        mkdir -p records
        printf '{"id":"%s","configuration":{"creationDate":"2026-01-01T00:00:00Z","labels":{%s},"image":{"reference":"%s","descriptor":{"digest":"%s"}}},"status":{"state":"stopped"}}\n' "$name" "$labels" "$image" "$digest" >"records/$name.json"
        printf 'create %s\n' "$name" >> calls
        ;;
      delete)
        for id do :; done
        rm "records/$id.json"
        printf 'delete %s\n' "$id" >> calls
        ;;
      kill)
        [ ! -f fail-stop ] || exit 27
        for id do :; done
        printf 'kill %s %s\n' "$3" "$id" >> calls
        stop_watch_run "$id"
        ;;
      stop|start)
        for id do :; done
        if [ "$1" = start ] && [ -p watch-started ]; then
          replica=${id##*-}
          exec 8<>"watch-start-$replica"
          exec 9<>watch-started
          printf '%s' "$replica" >&9
          read -r -t 25 release <&8 && [ "$release" = start ] || exit 125
          exec 8>&- 9>&-
        fi
        if [ -f foreground-watch ]; then
          path="records/$id.json"
          printf '%s %s\n' "$1" "$id" >> calls
          if [ "$1" = stop ]; then
            stop_watch_run "$id"
            exit 0
          fi
          count=1
          [ ! -f "records/$id.start" ] || count=$(($(cat "records/$id.start") + 1))
          printf '%s\n' "$count" >"records/$id.start"
          if [ -f block-replacement-start ] && [ "$id" = watch-project-web-1 ] && [ "$count" = 2 ]; then
            exec /usr/bin/perl watch-worker.pl
          fi
          gate="records/$id.$count.exit"
          if [ "$2" = --attach ]; then
            mkfifo "$gate"
            exec 7<>"$gate"
          fi
          started=$(printf '2026-01-01T01:00:%02dZ' "$count")
          sed -E "s/\"state\":\"stopped\"(,\"startedDate\":\"[^\"]*\")?/\"state\":\"running\",\"startedDate\":\"$started\"/" \
            "$path" >"$path.$$.new"
          mv "$path.$$.new" "$path"
          [ "$2" = --attach ] || exit 0
          printf '%s\n' "$$" >"records/$id.$count.ready.new"
          mv "records/$id.$count.ready.new" "records/$id.$count.ready"
          trap 'rm -f "$gate"' EXIT
          code=teardown
          read -r -t 25 code <&7 || :
          case "$code" in
            stop*) exit 143 ;;
            ''|teardown) exit 125 ;;
          esac
          set_watch_state "$path" stopped
          exit "$code"
        fi
        if [ "$1" = stop ]; then
          [ ! -f fail-stop ] || exit 27
          state=stopped
        else
          state=running
        fi
        sed -E "s/\"state\":\"[a-z]+\"(,\"startedDate\":\"[^\"]*\")?/\"state\":\"$state\",\"startedDate\":\"2026-01-01T01:00:00Z\"/" "records/$id.json" > "updated.$id"
        mv "updated.$id" "records/$id.json"
        printf '%s %s\n' "$1" "$id" >> calls
        ;;
      *) printf 'unexpected %s\n' "$*" >> calls; exit 64 ;;
    esac
    """#
}
