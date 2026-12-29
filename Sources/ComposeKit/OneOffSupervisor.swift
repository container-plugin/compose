import Darwin
import Foundation
import OSLog

extension Project {
  func hasOneOffPostStartHooks(_ service: String) -> Bool {
    !model["services"][service]["post_start"].array.isEmpty
  }

  func attachedRunFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("attached-run")
  }

  func claimAttachedRun(_ id: String, runID: String) throws -> FileHandle {
    try RuntimeFile(location: attachedRunFile(id), contents: Data(runID.utf8), mode: 0o600)
      .installLocked()
  }

  func hasAttachedRun(_ id: String) -> Bool {
    let fd = open(
      attachedRunFile(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
    guard fd >= 0 else { return errno == EWOULDBLOCK }
    close(fd)
    return false
  }

  func detachedRunFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("detached-run")
  }

  func isObservingRun(_ record: ContainerRecord) -> Bool {
    guard record.project == name, record.oneOff, let runID = record.labels[Label.runID] else {
      return false
    }
    let identity = Data(runID.utf8)
    return activeLease(detachedRunFile(record.id)) == identity
      || activeLease(attachedRunFile(record.id)) == identity
  }

  static func ownsAttachedRun(_ record: ContainerRecord) -> Bool {
    guard record.oneOff, let name = record.project,
      let runID = record.labels[Label.runID], UUID(uuidString: runID) != nil
    else { return false }
    let lease = runtimeFiles(project: name, id: record.id).appendingPathComponent("attached-run")
    return readActiveLease(lease) == Data(runID.utf8)
  }

  func activeLease(_ lease: URL) -> Data? { Self.readActiveLease(lease) }

  private static func readActiveLease(_ lease: URL) -> Data? {
    let fd = RuntimeFileSnapshot.openPrivate(lease, mode: O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard let data = try? handle.readToEnd(), flock(fd, LOCK_SH | LOCK_NB) != 0,
      errno == EWOULDBLOCK
    else { return nil }
    return data
  }

  func oneOffHealthConfigFile(_ id: String, runID: String) -> URL {
    runtimeFiles(id).appendingPathComponent("health-\(runID).json")
  }
}

extension Engine {
  func runDetached(
    _ launch: ContainerLaunch, command: LaunchCommand, name: String, service: String, runID: String,
    healthConfig: Value, logging: LogPolicy
  ) throws {
    if cli.dryRun {
      try cli.run(command, .create, .container(name))
      return try cli.run(["start", name], .start, .container(name))
    }
    guard try !cli.inventory().contains(where: { $0.id == name }) else {
      throw ComposeError("container name \(name) is already in use")
    }
    let remove = options.has("rm")
    let supervisor = OneOffSupervisor(
      engine: self, service: service, id: name, runID: runID, remove: remove)
    let child = try Compose.worker(
      [
        "__detached_run", project.name, service, name, runID, remove ? "remove" : "keep",
        options.runInput.rawValue,
      ])
    let ready = Pipe()
    child.standardOutput = ready
    try installRuntimeFiles(launch, id: name)
    do {
      try project.installRunLogging(logging, id: name, runID: runID)
      if !healthConfig.isNull {
        try RuntimeFile(
          location: project.oneOffHealthConfigFile(name, runID: runID),
          contents: JSONEncoder().encode(healthConfig), mode: 0o600
        ).install()
      }
      try RuntimeFile(
        location: project.detachedRunFile(name), contents: Data(runID.utf8), mode: 0o600
      ).install()
    } catch {
      discardRuntimeFiles(name)
      throw error
    }
    do {
      var create = command
      create.arguments.insert(contentsOf: ["--label", "\(Label.runID)=\(runID)"], at: 1)
      try cli.run(create, .create, .container(name))
      try child.run()
    } catch {
      _ = try? supervisor.finish(start: nil, code: nil)
      throw error
    }
    let started = ready.fileHandleForReading.readData(ofLength: 1) == Data([1])
    if started {
      defer { session.release() }
      if !options.has("quiet") { print(name) }
      if project.hasOneOffPostStartHooks(service) {
        let record = try oneOffRecord(id: name, service: service, runID: runID)
        try runOneOffPostStart(service: service, id: name, record: record)
      }
      return
    }
    session.release()
    let message = String(decoding: ready.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    child.waitUntilExit()
    let code = cli.terminationCode(child)
    throw ComposeError(
      message.isEmpty ? "could not start detached container \(name)" : message,
      code: code == 0 ? 1 : code)
  }

  func oneOffRecord(
    id: String, service: String, runID: String, check: (() throws -> Void)? = nil
  ) throws -> ContainerRecord? {
    let inventory =
      if let check { try cli.supervisionInventory(timeout: 5, check: check) } else {
        try cli.inventory()
      }
    return inventory.first {
      $0.id == id && $0.project == project.name && $0.oneOff && $0.service == service
        && $0.labels[Label.runID] == runID
    }
  }

  enum AutoRemovalOwner {
    case initStep(publicationConfirmed: Bool)
    case attached(refreshHosts: Bool)
  }

  @discardableResult
  func finishAutoRemoval(
    id: String, service: String, runID: String, owner: AutoRemovalOwner
  ) -> Bool {
    let cli = cli.boundedControl()
    var published = false
    if case .initStep(let confirmed) = owner { published = confirmed }
    let deadline = DispatchTime.now() + .seconds(5)
    let poll = DispatchSemaphore(value: 0)
    var inventoryError: (any Error)?
    while .now() < deadline {
      let current: ContainerRecord?
      do {
        current = try cli.supervisionInventory {
          guard .now() < deadline else {
            throw ComposeError("timed out waiting for container inventory")
          }
        }.first { $0.id == id }
        inventoryError = nil
      } catch {
        if .now() >= deadline { break }
        inventoryError = error
        _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(100)))
        continue
      }
      do {
        let owned =
          current?.project == project.name && current?.service == service
          && current?.oneOff == true && current?.labels[Label.runID] == runID
        if owned {
          published = true
        } else {
          switch owner {
          case .initStep:
            if published && current?.project != project.name {
              discardRuntimeFiles(id)
              return true
            }
            if published { return false }
          case .attached(let refresh):
            try session.acquire(project.name, dryRun: false, operation: .detachedCleanup)
            defer { session.release() }
            let lease = project.attachedRunFile(id)
            if current?.project != project.name,
              (try? RuntimeFileSnapshot.read(path: lease.path)) == Data(runID.utf8)
            {
              discardRuntimeFiles(id)
            }
            if refresh { refreshHosts(afterChangeTo: id) }
            return true
          }
        }
      } catch is Session.LockBusy {
      } catch {
        if .now() >= deadline { break }
        warn("cannot check automatic removal of container \(id): \(error)")
        return false
      }
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(100)))
    }
    if let inventoryError {
      warn("cannot check automatic removal of container \(id): \(inventoryError)")
    } else {
      warn("timed out confirming automatic removal of container \(id)")
    }
    return false
  }

  func observeRunStart(_ launcher: AttachedRun, id: String, service: String, runID: String)
    -> ContainerRecord?
  {
    let poll = DispatchSemaphore(value: 0)
    while launcher.isActive {
      let observed = try? oneOffRecord(id: id, service: service, runID: runID) {
        guard launcher.isActive else { throw CancellationError() }
      }
      if let observed, observed.startIdentity != nil { return observed }
      if launcher.isActive { _ = poll.wait(timeout: .now() + .milliseconds(100)) }
    }
    return nil
  }

  func startOneOffHealth(
    _ config: Value, for instance: ContainerRecord, observer: UUID? = nil,
    while isActive: @escaping () -> Bool
  ) throws -> Healthcheck? {
    guard instance.running, isActive() else { return nil }
    let deadline = DispatchTime.now() + .seconds(5)
    func check() throws {
      guard isActive() else { throw CancellationError() }
      guard DispatchTime.now() < deadline else {
        throw ComposeError("timed out preparing health monitoring for \(instance.id)")
      }
    }
    guard let health = try resolveHealthcheck(config, for: instance, check: check) else {
      return nil
    }
    try health.validate()
    guard
      let current = try oneOffHealthInventory(for: instance, check: check)
        .first(where: { $0.id == instance.id }),
      current.running, current.isSameContainer(as: instance),
      current.startIdentity == instance.startIdentity, isActive()
    else { return nil }
    try project.saveHealth(.starting, for: instance, observer: observer)
    return health
  }

  func monitorOneOffHealth(
    _ health: Healthcheck, for instance: ContainerRecord, observer: UUID? = nil,
    probeImmediately: Bool = false, while isActive: () -> Bool
  ) throws {
    try monitorHealth(health, for: instance, probeImmediately: probeImmediately, while: isActive) {
      state, failure in
      guard isActive() else { return }
      try project.saveHealth(state, for: instance, observer: observer, failure: failure)
    }
  }

  func reportOneOffHealthError(_ error: Error, id: String) {
    if error is CancellationError { return }
    let logger = Logger(subsystem: "container-compose", category: "one-off-health")
    logger.error(
      "Health monitoring for \(id, privacy: .public) failed: \(error.localizedDescription)")
  }

  func runOneOffPostStart(
    service: String, id: String, record: ContainerRecord?, check: () throws -> Void = {}
  ) throws {
    guard let record, record.running else {
      throw ComposeError("container \(id) stopped before its post_start hooks could run")
    }
    try runHooks(.postStart, service: service, container: record, check: check)
  }
}

struct OneOffSupervisor {
  private enum CleanupError: Error {
    case inventory
    case deletion(Int32?)
  }

  private static let logger = Logger(subsystem: "container-compose", category: "detached-run")

  let engine: Engine
  let service: String
  let id: String
  let runID: String
  let remove: Bool

  private var project: Project { engine.project }
  private var cli: AppleCLI { engine.cli }
  private var lease: URL { project.detachedRunFile(id) }
  private var ownsLease: Bool { (try? Data(contentsOf: lease)) == Data(runID.utf8) }

  static func run(_ arguments: [String]) throws -> Int32 {
    guard arguments.count == 7, UUID(uuidString: arguments[4]) != nil,
      ["remove", "keep"].contains(arguments[5]), let input = RunInput(rawValue: arguments[6])
    else { throw ComposeError("invalid detached run request") }
    let project = Project(name: arguments[1], directory: .currentDirectory(), files: [], model: [:])
    let engine = Engine(project: project, options: Options(command: "run"), cli: AppleCLI())
    let supervisor = Self(
      engine: engine, service: arguments[2], id: arguments[3], runID: arguments[4],
      remove: arguments[5] == "remove")
    return try supervisor.supervise(input: input)
  }

  private func ownedContainer() throws -> ContainerRecord? {
    try engine.oneOffRecord(id: id, service: service, runID: runID)
  }

  private func supervise(input mode: RunInput) throws -> Int32 {
    let fd = open(lease.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ComposeError("no detached run requested for \(id)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0, ownsLease else {
      throw ComposeError("detached run request for \(id) changed or is already active")
    }
    signal(SIGPIPE, SIG_IGN)
    let start: AttachedStart
    let output: ServiceOutput
    var mirrors: [BindFileMirror.Observation] = []
    defer { withExtendedLifetime(mirrors) {} }
    do {
      guard let previous = try ownedContainer(), previous.operationFinished,
        previous.startIdentity == nil
      else { throw ComposeError("container \(id) changed before detached start") }
      mirrors = try BindFileMirror.observe(previous)
      output = try ServiceOutput(
        project: project, record: previous, mode: mode, logging: project.runLogging(previous))
      start = try launch(previous, output: output)
    } catch {
      respond(started: false, detail: error.localizedDescription)
      reconcile(start: nil, code: nil)
      return (error as? ComposeError)?.code ?? 1
    }
    let hosts = start.instance.flatMap { instance in
      engine.observeHosts(for: instance) { start.process.isRunning && ownsLease }
    }
    defer { hosts?.cancel() }
    if let instance = start.instance {
      do {
        try output.markStarted(instance)
        if instance.running { project.notifyHostChanges(for: instance) }
      } catch {
        Self.logger.error(
          "Cannot publish attachment for \(id, privacy: .public): \(error.localizedDescription)")
      }
      if ServiceHosts(instance)?.networks.isEmpty == false {
        engine.refreshHosts(afterChangeTo: id)
      }
      respond(started: true)
      func active() -> Bool { start.process.isRunning && ownsLease }
      do {
        if let health = try engine.startOneOffHealth(
          readHealthConfig(), for: instance, while: active)
        {
          try engine.monitorOneOffHealth(health, for: instance, while: active)
        }
      } catch {
        engine.reportOneOffHealthError(error, id: id)
      }
    }
    start.process.waitUntilExit()
    let code = cli.terminationCode(start.process)
    output.finish(exitCode: start.process.terminationReason == .exit ? code : nil)
    if start.instance == nil {
      respond(started: false, detail: output.diagnostic)
    }
    reconcile(
      start: start.instance, code: start.process.terminationReason == .exit ? code : nil)
    return code
  }

  private func readHealthConfig() throws -> Value {
    let file = project.oneOffHealthConfigFile(id, runID: runID)
    do {
      return try JSONDecoder().decode(Value.self, from: Data(contentsOf: file))
    } catch CocoaError.fileReadNoSuchFile {
      return .null
    }
  }

  private func launch(_ previous: ContainerRecord, output: ServiceOutput) throws -> AttachedStart {
    let flags = output.interactive ? ["--interactive"] : []
    let child = try cli.process(["start", "--attach"] + flags + [id])
    try output.run(child)
    let poll = DispatchSemaphore(value: 0)
    func observe() -> ContainerRecord? {
      guard let record = try? ownedContainer(), record.isSameContainer(as: previous),
        record.startIdentity != nil
      else { return nil }
      return record
    }
    while child.isRunning && ownsLease {
      if let instance = observe() {
        return AttachedStart(process: child, instance: instance, owner: .supervisor)
      }
      _ = poll.wait(timeout: .now() + .milliseconds(100))
    }
    return AttachedStart(process: child, instance: observe(), owner: .supervisor)
  }

  private func respond(started: Bool, detail: String = "") {
    // The run still needs cleanup if its caller exits before reading the response.
    try? FileHandle.standardOutput.write(contentsOf: Data([started ? 1 : 0]) + Data(detail.utf8))
    try? FileHandle.standardOutput.close()
  }

  private func reconcile(start: ContainerRecord?, code: Int32?) {
    let poll = DispatchSemaphore(value: 0)
    var inventoryFailureDeadline: DispatchTime?
    var interval = 250
    while ownsLease {
      do {
        try engine.session.acquire(project.name, dryRun: false, operation: .detachedCleanup)
        defer { engine.session.release() }
        if try finish(start: start, code: code) { return }
        inventoryFailureDeadline = nil
        interval = 250
      } catch is Session.LockBusy {
        interval = 250
      } catch CleanupError.inventory {
        let deadline = inventoryFailureDeadline ?? (.now() + .seconds(30))
        if .now() >= deadline {
          reportCleanupError("container inventory unavailable")
          return
        }
        inventoryFailureDeadline = deadline
        interval = min(interval * 2, 2_000)
      } catch CleanupError.deletion(let status) {
        reportCleanupError(
          status.map { "container delete exited with status \($0)" } ?? "container delete failed")
        return
      } catch {
        reportCleanupError(
          (error as? ComposeError)?.description ?? "cannot create project lock directory")
        return
      }
      _ = poll.wait(timeout: .now() + .milliseconds(interval))
    }
  }

  private func reportCleanupError(_ reason: String) {
    guard ownsLease else { return }
    let run = "\(project.name)/\(id)"
    Self.logger.error(
      "Detached run cleanup for \(run, privacy: .public) failed: \(reason, privacy: .public)"
    )
  }

  private func cleanupRecord() throws -> ContainerRecord? {
    do {
      return try ownedContainer()
    } catch {
      throw CleanupError.inventory
    }
  }

  @discardableResult
  fileprivate func finish(start: ContainerRecord?, code: Int32?) throws -> Bool {
    guard ownsLease else { return true }
    let record = try cleanupRecord()
    guard ownsLease else { return true }
    if let current = record {
      let failed = start == nil && current.startIdentity == nil
      guard current.operationFinished else { return false }
      if let start { project.notifyHostChanges(for: start) }
      if remove || failed {
        do {
          _ = try cli.capture(["delete", "--", id], discardOutput: true)
        } catch {
          let status = (error as? ComposeError)?.code
          if let remaining = try cleanupRecord() {
            guard remaining.operationFinished else { return false }
            throw CleanupError.deletion(status)
          }
        }
        guard ownsLease else { return true }
        engine.discardUnusedAnonymousVolumes(Array(LaunchResources(current).volumes.keys))
      } else {
        if let start, let code,
          current.isSameContainer(as: start), current.startIdentity == start.startIdentity
        {
          project.recordExit(code, for: current)
        }
        engine.releaseFinishedModelRelay(current)
        if ServiceHosts(current)?.networks.isEmpty == false {
          engine.refreshHosts(afterChangeTo: id)
        }
        return true
      }
    }
    if record == nil, let start { project.notifyHostChanges(for: start) }
    let refresh = FileManager.default.fileExists(atPath: project.hostFile(id).path)
    engine.discardRuntimeFiles(id)
    if refresh { engine.refreshHosts(afterChangeTo: id) }
    return true
  }
}
