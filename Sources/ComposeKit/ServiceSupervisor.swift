import Darwin
import Foundation

extension Compose {
  static func worker(_ arguments: [String]) throws -> Process {
    guard let executable = Bundle.main.executableURL else {
      throw ComposeError("cannot locate the Compose executable for supervision")
    }
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = URL(fileURLWithPath: "/")
    let inherited = [
      "HOME", "CFFIXED_USER_HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "SSH_AUTH_SOCK",
    ]
    child.environment = ProcessInfo.processInfo.environment.filter {
      inherited.contains($0.key) || $0.key.hasPrefix("CONTAINER_")
    }
    child.arguments = arguments
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    return child
  }
}

extension Engine {
  func launchSupervisor(
    _ id: String, service: String, restarting: ContainerRecord?,
    check: () throws -> Void
  ) throws -> AttachedStart? {
    let request = UUID()
    let child = try Compose.worker(["__supervise", project.name, service, id, request.uuidString])
    let ready = Pipe()
    child.standardOutput = ready
    func checkReadiness() throws {
      try cli.watchCancellation?.check()
      try check()
    }
    let launch = try project.withServiceLock(id) { () -> (ContainerRecord, FileHandle)? in
      let inventory = try cli.supervisionInventory(check: checkReadiness)
      let observed = try supervisedRecord(
        id, service: service, replacing: restarting, in: inventory)
      guard let observed, !observed.running,
        let ownership = try project.claimSupervisor(id, request: request)
      else { return nil }
      try checkReadiness()
      // The worker inherits the lock before this process releases its descriptor.
      child.standardInput = ownership
      try cli.admitWatchCommand { try child.run() }
      return (observed, ownership)
    }
    guard let (previous, ownership) = launch else { return nil }
    defer { try? ownership.close() }
    let reader = ready.fileHandleForReading
    var readiness: Data?
    do {
      readiness = try awaitSupervisorReadiness(reader, check: checkReadiness)
      try cli.watchCancellation?.check()
      guard readiness == Data([1]) else {
        let data: Data
        if cli.watchCancellation != nil {
          data = try awaitSupervisorReadiness(reader, readToEnd: true, check: checkReadiness)
          let poll = DispatchSemaphore(value: 0)
          while child.isRunning {
            try checkReadiness()
            _ = poll.wait(timeout: .now() + .milliseconds(40))
          }
        } else {
          data = reader.readDataToEndOfFile()
        }
        let detail = String(decoding: data, as: UTF8.self)
        child.waitUntilExit()
        if restarting != nil,
          try supervisedRecord(
            id, service: service, replacing: restarting,
            in: cli.supervisionInventory(check: checkReadiness))
            == nil
        {
          return nil
        }
        let code = cli.terminationCode(child)
        throw ComposeError(
          detail.isEmpty
            ? "could not start supervised container \(id). Check container logs \(id)" : detail,
          code: code == 0 ? 1 : code)
      }
      let instance = try? supervisedRecord(
        id, service: service, replacing: cli.watchCancellation == nil ? restarting : previous,
        in: cli.supervisionInventory(check: checkReadiness))
      try cli.watchCancellation?.check()
      return AttachedStart(process: child, instance: instance, owner: .supervisor)
    } catch {
      let cancelledWatch = cli.watchCancellation != nil && error is CancellationError
      if readiness == nil || cancelledWatch {
        try ownership.seekToEnd()
        try ownership.write(contentsOf: Data([0]))
      }
      if cli.watchCancellation == nil && readiness == nil {
        if reader.readData(ofLength: 1) != Data([1]) {
          _ = reader.readDataToEndOfFile()
          child.waitUntilExit()
        }
      }
      guard cancelledWatch else { throw error }
      awaitCancelledHandoff(
        child, reader: reader, readiness: readiness, until: .now() + .seconds(1))
      guard let instance = recoverCancelledWatchStart(previous) else { throw CancellationError() }
      return AttachedStart(process: child, instance: instance, owner: .supervisor)
    }
  }

  private func awaitCancelledHandoff(
    _ child: Process, reader: FileHandle, readiness: Data?, until deadline: DispatchTime
  ) {
    let response =
      readiness
      ?? (try? awaitSupervisorReadiness(reader) {
        guard DispatchTime.now() < deadline else { throw CancellationError() }
      })
    guard response != Data([1]) else { return }
    let poll = DispatchSemaphore(value: 0)
    while child.isRunning && DispatchTime.now() < deadline {
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(40)))
    }
  }

  private func supervisedRecord(
    _ id: String, service: String, replacing: ContainerRecord?, in inventory: [ContainerRecord]
  ) throws -> ContainerRecord? {
    guard let observed = inventory.first(where: { $0.id == id }) else { return nil }
    if let replacing {
      guard observed.isSameContainer(as: replacing) else {
        throw ComposeError(
          "container \(id) changed during reconciliation; retry \(options.command)")
      }
    } else if !observed.isWorkload(in: project.name) || observed.service != service
      || observed.oneOff
    {
      return nil
    }
    return observed
  }

  private func awaitSupervisorReadiness(
    _ reader: FileHandle, readToEnd: Bool = false, check: () throws -> Void
  ) throws -> Data {
    var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var output = Data()
    while true {
      try check()
      let ready = poll(&descriptor, 1, 40)
      if ready > 0 {
        let chunk = try reader.read(upToCount: readToEnd ? 4096 : 1) ?? Data()
        if !readToEnd { return chunk }
        if chunk.isEmpty { return output }
        output.append(chunk)
      }
      if ready < 0 && errno != EINTR {
        throw ComposeError("cannot read supervision readiness: \(String(cString: strerror(errno)))")
      }
    }
  }
}

struct ServiceSupervisor {
  private struct CompletedAttempt: Codable {
    let started: String?
    let exitCode: Int32?
    let uptime: Double
  }

  private struct FinishedStart {
    let record: ContainerRecord
    let exitCode: Int32?
  }

  let engine: Engine
  let service: String
  let id: String
  let request: UUID
  var project: Project { engine.project }

  static func run(_ arguments: [String]) throws -> Int32 {
    guard arguments.count >= 5, let request = UUID(uuidString: arguments[4]) else {
      throw ComposeError("invalid service supervisor request")
    }
    let project = Project(name: arguments[1], directory: .currentDirectory(), files: [], model: [:])
    let engine = Engine(project: project, options: Options(command: "start"), cli: AppleCLI())
    let supervisor = ServiceSupervisor(
      engine: engine, service: arguments[2], id: arguments[3], request: request)
    try project.verifySupervisorOwnership(supervisor.id)
    if arguments[0] == "__observe_start", arguments.count == 9,
      let parent = pid_t(arguments[8])
    {
      return try supervisor.observe(
        container: arguments[5], started: arguments[6], first: arguments[7] == "first",
        parent: parent)
    }
    guard arguments[0] == "__supervise", arguments.count == 5 else {
      throw ComposeError("invalid service supervisor request")
    }
    return try supervisor.supervise()
  }

  private var token: Data { Data(request.uuidString.utf8) }

  private var enabled: Bool {
    (try? Data(contentsOf: project.supervisorFile(id))) == token
  }

  private func checkEnabled() throws {
    guard enabled else { throw CancellationError() }
  }

  private var ownsStart: Bool {
    guard let data = try? Data(contentsOf: project.supervisorFile(id)) else { return false }
    return data == token || data == token + Data([0])
  }

  private func settings() throws -> ServiceSettings {
    try JSONDecoder().decode(
      ServiceSettings.self, from: Data(contentsOf: project.serviceSettingsFile(id)))
  }

  private func creationIdentity(_ record: ContainerRecord) throws -> String {
    let config = record.raw["configuration"]
    let state: Value = [
      "id": .string(record.id), "labels": config["labels"],
      "created": config["creationDate"], "image": config["image"]["descriptor"]["digest"],
    ]
    return digest(try state.json())
  }

  private func supervise() throws -> Int32 {
    let settings = try settings()
    let inventory = try engine.cli.supervisionInventory(check: checkEnabled)
    guard enabled,
      let initial = inventory.first(where: {
        $0.id == id && $0.project == project.name && $0.service == service && !$0.oneOff
      }),
      initial.configHash == settings.hash, !initial.running
    else { throw ComposeError("container \(id) changed before supervised start") }
    let container = try creationIdentity(initial)
    defer {
      if initial.labels[Label.modelRelay] != nil && enabled {
        try? project.withServiceLock(id) {
          if enabled, let current = try engine.currentContainer(initial),
            current.operationFinished
          {
            engine.releaseFinishedModelRelay(current)
          }
        }
      }
    }
    let poll = DispatchSemaphore(value: 0)
    var started = initial.raw["status"]["startedDate"].string
    var retries = 0
    var first = true
    var code: Int32 = 0
    while enabled {
      let child = try Compose.worker([
        "__observe_start", project.name, service, id, request.uuidString, container,
        started ?? "", first ? "first" : "retry", String(getpid()),
      ])
      // The observer retains the lock and records this attempt if the retry worker dies.
      let ownership = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3)
      guard ownership >= 0 else { throw ComposeError("cannot retain supervision of \(id)") }
      let handle = FileHandle(fileDescriptor: ownership, closeOnDealloc: true)
      child.standardInput = handle
      let channel = Pipe()
      child.standardOutput = channel
      try child.run()
      try handle.close()
      let result = channel.fileHandleForReading
      let ready = result.readData(ofLength: 1) == Data([1])
      let attemptStarted = ProcessInfo.processInfo.systemUptime
      if first && ready {
        reportReadiness(Data([1]))
        first = false
      }
      let data = result.readDataToEndOfFile()
      child.waitUntilExit()
      let status = engine.cli.terminationCode(child)
      if first {
        reportReadiness(Data([0]) + data)
      }
      guard ready else { return status == 0 ? code : status }
      let completed: CompletedAttempt
      if data.isEmpty {
        guard child.terminationReason == .uncaughtSignal, let policy = settings.policy,
          let recovered = recoverAttempt(initial, policy: policy)
        else { return status == 0 ? code : status }
        completed = try completeAttempt(
          recovered, uptime: ProcessInfo.processInfo.systemUptime - attemptStarted)
        code = completed.exitCode ?? status
      } else {
        completed = try JSONDecoder().decode(CompletedAttempt.self, from: data)
        code = status
      }
      started = completed.started
      guard enabled,
        let delay = settings.policy?.nextDelay(
          after: completed.exitCode, uptime: completed.uptime, retries: &retries)
      else { break }
      let deadline = ProcessInfo.processInfo.systemUptime + delay
      while enabled {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        _ = poll.wait(timeout: .now() + min(remaining, 0.25))
      }
    }
    return code
  }

  private func reportReadiness(_ message: Data) {
    let output = FileHandle.standardOutput
    _ = fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1)
    try? output.write(contentsOf: message)
    try? output.close()
  }

  private func recoverAttempt(_ initial: ContainerRecord, policy: RestartPolicy) -> FinishedStart? {
    let poll = DispatchSemaphore(value: 0)
    while enabled {
      let inventory: [ContainerRecord]
      do {
        inventory = try engine.cli.supervisionInventory(check: checkEnabled)
      } catch {
        guard enabled, policy.recoversRuntimeInterruption else { return nil }
        _ = poll.wait(timeout: .now() + .seconds(1))
        continue
      }
      guard let current = inventory.first(where: { $0.id == id }),
        current.isSameContainer(as: initial)
      else { return nil }
      if current.operationFinished && current.raw["status"]["startedDate"].isNull {
        return FinishedStart(record: current, exitCode: nil)
      }
      guard ObservedStart.read(current, in: project)?.supervisor == request else { return nil }
      if current.operationFinished {
        return FinishedStart(
          record: current, exitCode: project.exitCode(for: current).flatMap(Int32.init(exactly:)))
      }
      _ = poll.wait(timeout: .now() + .milliseconds(250))
    }
    return nil
  }

  private func completeAttempt(_ finished: FinishedStart, uptime: Double) throws -> CompletedAttempt
  {
    try project.withServiceLock(id) {
      guard ownsStart, let exitCode = finished.exitCode,
        project.savedExit(for: finished.record) == nil
      else { return }
      project.recordExit(exitCode, for: finished.record)
      project.recordEvent(
        "die", for: finished.record, attributes: ["exitCode": String(exitCode)],
        supervisor: request)
    }
    project.notifyHostChanges(for: finished.record)
    engine.refreshHosts(afterChangeTo: id)
    return CompletedAttempt(
      started: finished.record.raw["status"]["startedDate"].string,
      exitCode: finished.exitCode, uptime: uptime)
  }

  private func observe(container: String, started: String, first: Bool, parent: pid_t) throws
    -> Int32
  {
    signal(SIGPIPE, SIG_IGN)
    let settings = try settings()
    let recoverRuntime = settings.policy?.recoversRuntimeInterruption == true
    let poll = DispatchSemaphore(value: 0)
    var mirrors: [BindFileMirror.Observation] = []
    defer { withExtendedLifetime(mirrors) {} }
    func checkStart() throws {
      try checkEnabled()
      guard getppid() == parent else { throw CancellationError() }
    }
    while enabled && getppid() == parent {
      var unavailable = false
      let launched: (AttachedStart, ServiceOutput, Healthcheck?)? = try project.withServiceLock(id)
      {
        guard enabled, getppid() == parent else { return nil }
        let inventory: [ContainerRecord]
        do {
          inventory = try engine.cli.supervisionInventory(check: checkStart)
        } catch is CancellationError {
          return nil
        } catch {
          guard !first, recoverRuntime else { throw error }
          unavailable = true
          return nil
        }
        guard let current = inventory.first(where: { $0.id == id }),
          current.operationFinished, try creationIdentity(current) == container
        else { return nil }
        let date = current.raw["status"]["startedDate"].string
        guard (date ?? "") == started || (!first && recoverRuntime && date == nil) else {
          return nil
        }
        let healthcheck: Healthcheck?
        if let config = settings.healthcheckConfig {
          healthcheck = try engine.resolveHealthcheck(config, for: current, check: checkStart)
        } else {
          healthcheck = settings.healthcheck
        }
        try healthcheck?.validate()
        if !first && current.labels[Label.modelRelay] != nil {
          try engine.prepareExistingHosts(current)
        }
        mirrors = try BindFileMirror.observe(current)
        let output = try ServiceOutput(project: project, record: current, settings: settings)
        try project.clearExitStatus(id)
        let start = try engine.startAttached(
          current, output: output, interactive: settings.input == true, check: checkStart)
        guard let record = start.instance else {
          start.process.waitUntilExit()
          output.finish()
          let status = engine.cli.terminationCode(start.process)
          try? FileHandle.standardOutput.write(
            contentsOf: Data([0]) + Data(output.diagnostic.utf8))
          throw ComposeError("container \(id) did not start", code: status == 0 ? 1 : status)
        }
        try output.markStarted(record, supervisor: request)
        if record.running { project.notifyHostChanges(for: record) }
        project.recordEvent("start", for: record)
        if healthcheck != nil { try project.saveHealth(.starting, for: record) }
        try? FileHandle.standardOutput.write(contentsOf: Data([1]))
        if !first && record.running { engine.refreshHosts(afterChangeTo: id) }
        return (start, output, healthcheck)
      }
      if unavailable {
        _ = poll.wait(timeout: .now() + .seconds(1))
        continue
      }
      guard let (launch, output, healthcheck) = launched, let instance = launch.instance else {
        return 0
      }
      let hosts = engine.observeHosts(for: instance) { enabled && launch.process.isRunning }
      defer { hosts?.cancel() }
      let started = ProcessInfo.processInfo.systemUptime
      if let check = healthcheck, instance.running {
        try engine.monitorHealth(
          check, for: instance, while: { enabled && launch.process.isRunning },
          publish: { state, failure in
            try project.withServiceLock(id) {
              guard enabled, launch.process.isRunning else { return }
              try project.saveHealth(state, for: instance, failure: failure)
            }
          })
      }
      launch.process.waitUntilExit()
      let uptime = ProcessInfo.processInfo.systemUptime - started
      let code = engine.cli.terminationCode(launch.process)
      output.finish(exitCode: launch.process.terminationReason == .exit ? code : nil)
      guard
        let finished = finishedStart(
          instance, process: launch.process, recoverRuntime: recoverRuntime)
      else { return code }
      let result = try completeAttempt(finished, uptime: uptime)
      try? FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result))
      return code
    }
    return 0
  }

  private func finishedStart(
    _ launched: ContainerRecord, process: Process, recoverRuntime: Bool
  ) -> FinishedStart? {
    guard let identity = launched.startIdentity else { return nil }
    var interrupted = process.terminationReason != .exit
    let poll = DispatchSemaphore(value: 0)
    var deadline = DispatchTime.now() + .seconds(5)
    while ownsStart {
      let inventory: [ContainerRecord]
      do {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline.uptimeNanoseconds else { return nil }
        let remaining = Double(deadline.uptimeNanoseconds - now) / 1e9
        inventory = try engine.cli.supervisionInventory(timeout: remaining) {
          guard ownsStart else { throw CancellationError() }
        }
      } catch {
        guard enabled, recoverRuntime else { return nil }
        interrupted = true
        _ = poll.wait(timeout: .now() + .seconds(1))
        deadline = .now() + .seconds(5)
        continue
      }
      guard let current = inventory.first(where: { $0.id == id }),
        current.isSameContainer(as: launched)
      else { return nil }
      // Apple reloads stopped containers without a start date when its API server restarts.
      let reset = current.operationFinished && current.raw["status"]["startedDate"].isNull
      guard current.startIdentity == identity || reset else { return nil }
      if current.operationFinished {
        let native = reset ? nil : current.operationExitCode.flatMap(Int32.init(exactly:))
        let attached = interrupted || reset ? nil : engine.cli.terminationCode(process)
        return FinishedStart(record: current, exitCode: native ?? attached)
      }
      guard DispatchTime.now() < deadline else { return nil }
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(100)))
    }
    return nil
  }
}
