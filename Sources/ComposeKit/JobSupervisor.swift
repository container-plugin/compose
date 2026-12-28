import Darwin
import Foundation
import Synchronization

struct JobSupervisor {
  private static let queueLabel = "com.docker.compose.schedule-queued-fire"

  private struct Launch {
    let id: String
    let runID: String
    let container: ContainerLaunch
    let command: LaunchCommand
    let logging: LogPolicy
  }

  private struct PublishedHosts {
    let observer: HostsObservation?
  }

  private struct Run {
    let process: Process?
    var instance: ContainerRecord
    var output: ServiceOutput?
    var observation: Observation?
    var hosts: PublishedHosts?
    var lease: FileHandle?
    var hostNetworks: Set<String>
    var mirrors: [BindFileMirror.Observation] = []
    var nativeExit: NativeExit?
  }

  private struct LiveExit {
    let instance: ContainerRecord
    let observer: NativeExit

    func matches(_ record: ContainerRecord) -> Bool {
      record.isSameContainer(as: instance) && record.startIdentity == instance.startIdentity
    }
  }

  private enum Stage {
    case attaching(Launch)
    case running(Run)
    case finished(JobOutcome)

    var inProgress: Bool {
      if case .finished = self { return false }
      return true
    }

    var needsObservation: Bool {
      switch self {
      case .attaching: return true
      case .running(let run):
        return run.instance.startIdentity == nil || run.process?.isRunning != true
      case .finished: return false
      }
    }
  }

  private enum Readiness {
    case waiting, ready, unavailable
  }

  private final class Results {
    let project: Project
    let root: String
    private(set) var saved: ScheduledJobResult

    init(_ record: JobRegistration, project: Project) throws {
      self.project = project
      root = record.name
      saved =
        try ScheduledJobResult.read(root, in: project, registration: record.identity)
        ?? ScheduledJobResult(registration: record.identity, outcome: .unavailable)
    }

    func begin(_ record: ContainerRecord? = nil) throws {
      var next = saved
      next.outcome = nil
      next.active = record.flatMap { .init($0, in: project) }
      try publish(next)
    }

    func finish(_ name: String, _ outcome: JobOutcome, instance: ContainerRecord?) throws {
      var next = saved
      if name == root {
        next.active = nil
        next.outcome = outcome
      }
      if let code = outcome.code.flatMap(Int32.init(exactly:)), let instance,
        let attempt = ScheduledJobResult.Attempt(instance, in: project)
      {
        var exits = next.exits ?? [:]
        var completions = exits[name] ?? []
        completions.removeAll { $0.attempt == attempt }
        completions.append(.init(attempt: attempt, code: code))
        exits[name] = Array(completions.suffix(16))
        next.exits = exits
      } else if name != root {
        return
      }
      try publish(next)
    }

    private func publish(_ next: ScheduledJobResult) throws {
      try RuntimeFile(
        location: project.jobResultFile(root), contents: JSONEncoder().encode(next), mode: 0o600
      ).install()
      saved = next
    }
  }

  private enum QueuedPrerequisite: Codable {
    case starting(String)
    case finished(JobOutcome)
  }

  private struct QueuedFire: Codable {
    let registration: UUID
    let minute: Int
    var prerequisites: [String: QueuedPrerequisite]? = nil

    var key: String { "\(registration.uuidString):\(minute)" }
  }

  private final class Fire {
    let minute: Int
    let queueKey: String?
    let recoveredAttempts: [String: String]
    var stages: [String: Stage]
    var serviceExits: [String: [String: LiveExit]] = [:]

    var exited: Set<String> {
      Set(
        stages.compactMap { name, stage in
          guard case .running(let run) = stage, run.process?.isRunning == false else {
            return nil
          }
          return name
        })
    }

    init(_ minute: Int, stages: [String: Stage] = [:]) {
      self.minute = minute
      queueKey = nil
      recoveredAttempts = [:]
      self.stages = stages
    }

    init(_ queued: QueuedFire) {
      minute = queued.minute
      queueKey = queued.key
      recoveredAttempts = (queued.prerequisites ?? [:]).compactMapValues {
        guard case .starting(let runID) = $0 else { return nil }
        return runID
      }
      stages = (queued.prerequisites ?? [:]).compactMapValues {
        guard case .finished(let outcome) = $0 else { return nil }
        return .finished(outcome)
      }
    }
  }

  private final class Observation {
    final class Activity: Sendable {
      private let lease: Mutex<FileHandle?>
      private let file: URL

      init(_ lease: FileHandle?, file: URL) {
        self.lease = Mutex(lease)
        self.file = file
      }

      var active: Bool {
        lease.withLock { lease in
          guard let lease else { return false }
          var claimed = Darwin.stat()
          var published = Darwin.stat()
          return fstat(lease.fileDescriptor, &claimed) == 0 && lstat(file.path, &published) == 0
            && claimed.st_dev == published.st_dev && claimed.st_ino == published.st_ino
        }
      }

      func end() { lease.withLock { $0 = nil } }
    }

    let activity: Activity
    private let observer = UUID()
    private let monitoring = DispatchGroup()
    private var started = false

    init(engine: Engine, instance: ContainerRecord, runID: String) {
      let file = engine.project.scheduledHealthLeaseFile(instance.id)
      do {
        let lease = ScheduledHealthLease(runID: runID, observer: observer)
        activity = Activity(
          try engine.project.claimScheduledHealth(instance.id, lease: lease), file: file)
      } catch {
        engine.reportOneOffHealthError(error, id: instance.id)
        activity = Activity(nil, file: file)
      }
    }

    func start(engine: Engine, instance: ContainerRecord, process: Process?) {
      guard !started, activity.active else { return }
      started = true
      let config = engine.project.model["services"][instance.service ?? ""]["healthcheck"]
      let activity = self.activity
      let active: @Sendable () -> Bool = { process?.isRunning != false && activity.active }
      let health: Healthcheck
      do {
        guard
          let check = try engine.startOneOffHealth(
            config, for: instance, observer: observer, while: active)
        else {
          activity.end()
          return
        }
        health = check
      } catch {
        activity.end()
        engine.reportOneOffHealthError(error, id: instance.id)
        return
      }
      DispatchQueue.global().async(group: monitoring) { [observer] in
        defer { activity.end() }
        do {
          try engine.monitorOneOffHealth(
            health, for: instance, observer: observer, probeImmediately: process == nil,
            while: active)
        } catch {
          engine.reportOneOffHealthError(error, id: instance.id)
        }
      }
    }

    func stop() {
      activity.end()
      monitoring.wait()
    }

    deinit { stop() }
  }

  private let job: JobDefinition
  private let engine: Engine
  private let schedules: [JobSchedule]
  private let peerSchedules: [String: [JobSchedule]]
  private let file: URL
  private let registration: Data
  private let wake = DispatchSemaphore(value: 0)

  static func run(_ arguments: [String]) throws -> Int32 {
    guard arguments.count == 2, let token = UUID(uuidString: arguments[1]) else {
      throw ComposeError("invalid schedule request")
    }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let job = try JSONDecoder().decode(JobDefinition.self, from: data)
    let engine = job.engine()
    let file = engine.project.registrationFile(job.name)
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ComposeError("no schedule registered for \(job.name)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      throw ComposeError("schedule for \(job.name) is already active")
    }
    let registration = try Data(contentsOf: file)
    let record = try JSONDecoder().decode(JobRegistration.self, from: registration)
    guard record.token == token, record.name == job.name,
      record.hash == digest(String(decoding: data, as: UTF8.self))
    else {
      throw ComposeError("schedule changed before registration")
    }
    let supervisor = try JobSupervisor(
      job: job, engine: engine, schedules: job.schedules.map(JobSchedule.init),
      peerSchedules: (job.scheduledDependencies ?? [:]).mapValues {
        try $0["triggers"]["schedule"].array.map(JobSchedule.init)
      },
      file: file, registration: registration)
    try supervisor.supervise(fd, record: record)
    return 0
  }

  private var cleanupFile: URL { engine.project.jobCleanupFile(job.name) }

  private var enabled: Bool { (try? Data(contentsOf: file)) == registration }

  private func supervise(_ fd: Int32, record: JobRegistration) throws {
    let cancellation = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.delete, .rename], queue: .global())
    cancellation.setEventHandler { [wake] in wake.signal() }
    cancellation.resume()
    defer { cancellation.cancel() }
    var previous = record.previous
    var fire: Fire?
    var recovering = true
    let results = try Results(record, project: engine.project)
    let queueFile = engine.project.jobQueueFile(job.name)
    var pending: QueuedFire?
    do {
      let data = try Data(contentsOf: queueFile)
      let saved = try JSONDecoder().decode(QueuedFire.self, from: data)
      if saved.registration == record.identity { pending = saved }
    } catch CocoaError.fileReadNoSuchFile {}

    func account(through minute: Int) throws {
      guard minute > previous else { return }
      try RuntimeFile.setModificationTime(minute * 60, for: fd)
      previous = minute
    }

    func savePending(_ queued: QueuedFire) throws {
      try RuntimeFile(
        location: queueFile, contents: JSONEncoder().encode(queued), mode: 0o600
      ).install()
      pending = queued
    }

    func savePrerequisite(_ name: String, state: QueuedPrerequisite, queueKey: String) throws {
      guard var queued = pending, queued.key == queueKey else { return }
      if case .finished? = queued.prerequisites?[name] { return }
      var prerequisites = queued.prerequisites ?? [:]
      prerequisites[name] = state
      queued.prerequisites = prerequisites
      try savePending(queued)
    }

    func consumePending() throws {
      guard let queued = pending else { return }
      try account(through: queued.minute)
      try FileManager.default.removeItem(at: queueFile)
      pending = nil
    }

    try FileHandle.standardOutput.write(contentsOf: Data([1]))
    try FileHandle.standardOutput.close()
    while enabled {
      let minute = Int(Date.now.timeIntervalSince1970 / 60)
      let isDue = schedules.contains { $0.fire(after: previous, at: minute) != nil }
      if recovering || isDue || fire != nil || pending != nil
        || FileManager.default.fileExists(atPath: cleanupFile.path)
      {
        do {
          try engine.session.acquire(job.projectName, dryRun: false, operation: .scheduledJob)
          defer { engine.session.release() }
          guard enabled else { return }
          try engine.drainJobVolumes(cleanupFile)
          if let queued = pending { try account(through: queued.minute) }
          let minute = Int(Date.now.timeIntervalSince1970 / 60)
          let due = schedules.compactMap { $0.fire(after: previous, at: minute) }
          let alreadyQueued = pending != nil
          // A snapshot taken before the guest starts can arrive after the attached process exits.
          let exited = fire?.exited ?? []
          let inventory = try engine.cli.inventory()
          if recovering, let attempt = results.saved.active {
            if let current = inventory.first(where: {
              owns($0, service: job.name) && attempt.matches($0, in: engine.project)
            }) {
              fire = Fire(minute, stages: [job.name: .running(adopt(current))])
            } else {
              try results.finish(job.name, .unavailable, instance: nil)
            }
          } else if fire == nil, let existing = occupied(job.name, inventory: inventory) {
            try results.begin(existing.instance)
            fire = Fire(minute, stages: [job.name: .running(existing)])
          } else if recovering, results.saved.outcome == nil, pending == nil {
            try results.finish(job.name, .unavailable, instance: nil)
          }
          recovering = false
          if let current = fire,
            try advance(
              current, inventory: inventory, exited: exited, results: results,
              consumePending: consumePending, savePrerequisite: savePrerequisite)
          {
            fire = nil
          }
          if fire == nil, let queued = pending {
            try results.begin()
            fire = Fire(queued)
            wake.signal()
          } else if fire == nil, !due.isEmpty, !alreadyQueued {
            try results.begin()
            fire = Fire(minute)
            wake.signal()
          } else if !alreadyQueued, due.contains(.queue) {
            let queued = QueuedFire(registration: record.identity, minute: minute)
            try savePending(queued)
          }
          try account(through: minute)
        } catch {
          _ = wake.wait(timeout: .now() + 1)
          continue
        }
      }
      try account(through: minute)
      let remaining = Double(minute + 1) * 60 - Date.now.timeIntervalSince1970
      let observe =
        fire.map {
          $0.stages[job.name] == nil || $0.stages.values.contains(where: \.needsObservation)
        } == true
      let interval = observe ? min(remaining, 1) : remaining
      _ = wake.wait(wallTimeout: .now() + max(0, interval))
    }
  }

  private func occupied(_ name: String, inventory: [ContainerRecord]) -> Run? {
    let id = job.containerID(for: name)
    return inventory.first {
      $0.id == id && owns($0, service: name) && !$0.operationFinished
    }.map(adopt)
  }

  private func adopt(_ instance: ContainerRecord) -> Run {
    let networks = Set((ServiceHosts(instance)?.networks ?? [:]).keys)
    return Run(process: nil, instance: instance, hostNetworks: networks)
  }

  private func owns(_ record: ContainerRecord, service: String) -> Bool {
    record.project == job.projectName && record.service == service && record.scheduled
      && (record.labels[Label.scheduleOwner] ?? record.service) == job.name
  }

  private func hasStarted(_ record: ContainerRecord) -> Bool {
    engine.project.exitIdentity(for: record) != nil || record.operationExitCode != nil
  }

  private func advance(
    _ fire: Fire, inventory: [ContainerRecord], exited: Set<String>, results: Results,
    consumePending: () throws -> Void,
    savePrerequisite: (String, QueuedPrerequisite, String) throws -> Void
  ) throws -> Bool {
    let workloads = (job.prerequisites ?? []) + [job.name]
    for name in workloads {
      let queueKey = name == job.name ? nil : fire.queueKey
      let attempt = fire.recoveredAttempts[name]
      func finished(_ outcome: JobOutcome, instance: ContainerRecord? = nil) throws -> Stage {
        try results.finish(name, outcome, instance: instance)
        if let queueKey { try savePrerequisite(name, .finished(outcome), queueKey) }
        return .finished(outcome)
      }
      let recovered = queueKey.flatMap { key in
        inventory.first {
          $0.id == job.containerID(for: name) && owns($0, service: name)
            && $0.labels[Self.queueLabel] == key
            && (attempt == nil || $0.labels[Label.runID] == attempt)
        }
      }
      if let stage = fire.stages[name] {
        switch stage {
        case .attaching(let launch):
          if let queueKey { try savePrerequisite(name, .starting(launch.runID), queueKey) }
          if let run = try attach(name, launch: launch, inventory: inventory, results: results) {
            fire.stages[name] = .running(run)
          } else {
            fire.stages[name] = try finished(.unavailable)
          }
        case .running(var run):
          do {
            fire.stages[name] = try reconcile(
              &run, inventory: inventory, finished: exited.contains(name), results: results,
              finish: finished)
          } catch {
            fire.stages[name] = .running(run)
            throw error
          }
        case .finished(let outcome):
          if let recovered, recovered.operationFinished,
            outcome.code == 0 || (!outcome.started && !hasStarted(recovered))
          {
            try engine.deleteJobRun(recovered, inventory: inventory, cleanupFile: cleanupFile)
          }
        }
        continue
      }
      if name != job.name && fire.stages[job.name] != nil { continue }
      if let existing = occupied(name, inventory: inventory) {
        if queueKey == nil || recovered != nil {
          if name == job.name { try results.begin(existing.instance) }
          fire.stages[name] = .running(existing)
        }
        continue
      }
      if let recovered, recovered.operationFinished, hasStarted(recovered) {
        let outcome = JobOutcome(started: true, code: engine.project.exitCode(for: recovered))
        fire.stages[name] = try finished(outcome, instance: recovered)
        if outcome.code == 0 {
          try engine.deleteJobRun(recovered, inventory: inventory, cleanupFile: cleanupFile)
        }
        continue
      }
      if attempt != nil {
        fire.stages[name] = try finished(.unavailable)
        continue
      }
      let queuedRoot = fire.queueKey != nil && name == job.name
      switch try dependenciesReady(name, fire: fire, inventory: inventory) {
      case .waiting: continue
      case .unavailable:
        if queuedRoot { try consumePending() }
        fire.stages[name] = try finished(.unavailable)
      case .ready:
        let current = try engine.cli.inventory()
        if let existing = occupied(name, inventory: current) {
          if queueKey == nil || existing.instance.labels[Self.queueLabel] == queueKey {
            if name == job.name { try results.begin(existing.instance) }
            fire.stages[name] = .running(existing)
          }
          continue
        }
        guard try dependenciesReady(name, fire: fire, inventory: current) == .ready else {
          continue
        }
        let id = job.containerID(for: name)
        let prior = current.first { $0.id == id }
        if let prior {
          guard owns(prior, service: name) else {
            if queuedRoot { try consumePending() }
            fire.stages[name] = try finished(.unavailable)
            continue
          }
          if let queueKey, prior.labels[Self.queueLabel] == queueKey, hasStarted(prior) {
            continue
          }
        }
        guard let launch = try prepareLaunch(name, inventory: current, queueKey: queueKey) else {
          if queuedRoot { try consumePending() }
          fire.stages[name] = try finished(.unavailable)
          continue
        }
        if let prior {
          guard try engine.deleteJobRun(prior, inventory: current, cleanupFile: cleanupFile) else {
            continue
          }
          try engine.drainJobVolumes(cleanupFile)
        }
        guard try !engine.cli.inventory().contains(where: { $0.id == id }) else { continue }
        try prepareRuntime(launch, service: name) {
          if queuedRoot { try consumePending() }
        }
        do {
          try create(launch)
          fire.stages[name] = .attaching(launch)
          wake.signal()
        } catch {
          fire.stages[name] = try finished(.unavailable)
        }
      }
    }
    if fire.stages[job.name] != nil { fire.serviceExits.removeAll() }
    guard case .finished = fire.stages[job.name] else { return false }
    return !fire.stages.values.contains(where: \.inProgress)
  }

  private func dependenciesReady(
    _ workload: String, fire: Fire, inventory: [ContainerRecord]
  ) throws -> Readiness {
    let edges = job.model["services"][workload]["depends_on"].object
    var waiting = false
    for (name, rule) in edges {
      let required = rule["required"].bool != false
      let condition = rule["condition"].string
      let ready: Readiness
      if job.prerequisites?.contains(name) == true {
        switch fire.stages[name] {
        case .none, .attaching: ready = .waiting
        case .running(let run):
          ready = jobReadiness(run.instance, condition: condition)
        case .finished(let outcome): ready = outcomeReadiness(outcome, condition: condition)
        }
      } else if let schedules = peerSchedules[name] {
        ready = try scheduleReadiness(
          name, condition: condition, schedules: schedules, inventory: inventory, fire: fire)
      } else {
        let observed = inventory.filter {
          $0.isWorkload(in: job.projectName) && $0.service == name && !$0.oneOff
        }
        let peers: [ContainerRecord]
        let restarting: Set<String>
        if condition == "service_completed_successfully" {
          (peers, restarting) = try engine.statusSnapshot(observed) { try engine.records([name]) }
          let previous = fire.serviceExits[name] ?? [:]
          fire.serviceExits[name] = try serviceExits(peers, previous: previous)
        } else {
          (peers, restarting) = (observed, [])
        }
        let observations = fire.serviceExits[name] ?? [:]
        let states = peers.map {
          serviceReadiness(
            $0, condition: condition, restarting: restarting.contains($0.id),
            observer: observations[$0.id]?.observer)
        }
        ready =
          if peers.isEmpty || states.contains(.unavailable) {
            .unavailable
          } else { states.contains(.waiting) ? .waiting : .ready }
      }
      if ready == .unavailable && required { return .unavailable }
      if ready == .waiting { waiting = true }
    }
    return waiting ? .waiting : .ready
  }

  private func serviceExits(_ peers: [ContainerRecord], previous: [String: LiveExit]) throws
    -> [String: LiveExit]
  {
    let candidates = try containerIndex(
      peers.filter {
        $0.startIdentity != nil && !engine.project.isSupervisedOrRestarting($0.id)
      })
    let retained = candidates.compactMapValues { peer -> LiveExit? in
      guard let existing = previous[peer.id], existing.matches(peer),
        !peer.running || !existing.observer.failed
      else { return nil }
      return existing
    }
    let starts = candidates.filter { $0.value.running && retained[$0.key] == nil }
    let observers = NativeExit.observe(starts, check: {})
    return candidates.compactMapValues { peer in
      if let existing = retained[peer.id] { return existing }
      return observers[peer.id].map { LiveExit(instance: peer, observer: $0) }
    }
  }

  private func serviceReadiness(
    _ peer: ContainerRecord, condition: String?, restarting: Bool, observer: NativeExit?
  ) -> Readiness {
    switch condition {
    case "service_healthy":
      guard peer.running, !peer.paused else { return .unavailable }
      switch engine.project.health(for: peer)?.state {
      case .healthy: return .ready
      case .starting: return .waiting
      default: return .unavailable
      }
    case "service_completed_successfully":
      guard peer.operationFinished, !restarting else { return .waiting }
      let code =
        engine.project.exitCode(for: peer)
        ?? observer?.verifiedExitCode(for: peer, check: {}).map(Int.init)
      return code == 0 ? .ready : .unavailable
    default: return peer.running && !peer.paused ? .ready : .unavailable
    }
  }

  private func scheduleReadiness(
    _ name: String, condition: String?, schedules: [JobSchedule], inventory: [ContainerRecord],
    fire: Fire
  ) throws -> Readiness {
    let project = engine.project
    let file = project.registrationFile(name)
    guard let data = try? Data(contentsOf: file) else { return .unavailable }
    let registration = try JSONDecoder().decode(JobRegistration.self, from: data)
    guard registration.name == name else { return .unavailable }
    let modified = try file.resourceValues(forKeys: [.contentModificationDateKey])
    let cursor =
      modified.contentModificationDate.map { Int($0.timeIntervalSince1970 / 60) }
      ?? registration.previous
    let currentMinute = Int(Date.now.timeIntervalSince1970 / 60)
    if schedules.contains(where: {
      $0.fire(after: cursor, at: currentMinute, through: fire.minute) != nil
    }) {
      return try registration.active(in: project) ? .waiting : .unavailable
    }
    let id = JobDefinition.containerID(
      project: job.projectName, job: name, separator: job.separator)
    let peer = inventory.first {
      $0.id == id && $0.project == job.projectName && $0.service == name && $0.scheduled
        && $0.labels[Label.scheduleOwner] == nil
        && !$0.operationFinished
    }
    if let peer, condition != "service_completed_successfully" {
      if condition == "service_healthy", try !registration.active(in: project) {
        return .unavailable
      }
      return jobReadiness(peer, condition: condition)
    }
    do {
      let data = try Data(contentsOf: project.jobQueueFile(name))
      let queued = try JSONDecoder().decode(QueuedFire.self, from: data)
      if queued.registration == registration.identity && queued.minute <= fire.minute {
        return try registration.active(in: project) ? .waiting : .unavailable
      }
    } catch CocoaError.fileReadNoSuchFile {}
    if peer != nil { return .waiting }
    guard
      let result = try? ScheduledJobResult.read(
        name, in: project, registration: registration.identity)
    else { return .unavailable }
    guard let outcome = result.outcome else {
      return try registration.active(in: project) ? .waiting : .unavailable
    }
    return outcomeReadiness(outcome, condition: condition)
  }

  private func outcomeReadiness(_ outcome: JobOutcome, condition: String?) -> Readiness {
    switch condition {
    case "service_healthy": return .unavailable
    case "service_completed_successfully": return outcome.code == 0 ? .ready : .unavailable
    default: return outcome.started ? .ready : .unavailable
    }
  }

  private func jobReadiness(_ peer: ContainerRecord, condition: String?) -> Readiness {
    guard peer.startIdentity != nil else { return .waiting }
    switch condition {
    case "service_completed_successfully": return .waiting
    case "service_healthy":
      guard peer.running, !peer.paused else { return .waiting }
      switch engine.project.health(for: peer, includingUnavailable: true)?.state {
      case .healthy: return .ready
      case .starting, nil: return .waiting
      case .unhealthy, .unavailable: return .unavailable
      }
    default: return .ready
    }
  }

  private func prepareLaunch(_ name: String, inventory: [ContainerRecord], queueKey: String?) throws
    -> Launch?
  {
    let id = job.containerID(for: name)
    let config = job.model["services"][name]
    var reservations = LaunchReservations(inventory)
    let released = reservations.releasePorts(for: [id])
    var portPlan = PortPlan(reserved: reservations.ports, reclaimable: released)
    let logging: LogPolicy
    do {
      logging = try LogPolicy(config, project: engine.project, service: name)
      try portPlan.add(service: name, name: id, in: engine)
    } catch { return nil }
    let defaults = try engine.localImageDefaults(for: name)
    let launch: ContainerLaunch
    do {
      let publications = try portPlan.bindings()[id] ?? []
      launch = try engine.containerLaunch(
        service: name, index: 1, name: id, oneOff: true, publications: publications,
        inventory: inventory, imageDefaults: defaults)
      try reservations.reserve(launch.resources, for: id, completesBeforeNext: false)
    } catch { return nil }
    let runID = UUID().uuidString
    var command = try launch.resolvingEntrypoint(in: engine).command(using: engine.cli)
    command.arguments.insert(contentsOf: ["--label", "\(Label.runID)=\(runID)"], at: 1)
    if name != job.name {
      command.arguments.insert(
        contentsOf: ["--label", "\(Label.scheduleOwner)=\(job.name)"], at: 1)
    }
    if let queueKey {
      command.arguments.insert(contentsOf: ["--label", "\(Self.queueLabel)=\(queueKey)"], at: 1)
    }
    return Launch(id: id, runID: runID, container: launch, command: command, logging: logging)
  }

  private func prepareRuntime(_ plan: Launch, service: String, accept: () throws -> Void) throws {
    let launch = plan.container
    try engine.ensureBindDirectories(launch.bindDirectories, service: service)
    try engine.trackJobVolumes(launch.newAnonymousVolumes, cleanupFile: cleanupFile)
    _ = try engine.createAnonymousVolumes(launch.newAnonymousVolumes)
    do {
      try engine.installRuntimeFiles(launch, id: plan.id)
      try engine.project.installRunLogging(plan.logging, id: plan.id, runID: plan.runID)
      try accept()
    } catch {
      if (try? engine.cli.inventory().contains(where: { $0.id == plan.id })) == false {
        engine.discardRuntimeFiles(plan.id)
      }
      throw error
    }
  }

  private func create(_ plan: Launch) throws {
    let id = plan.id
    do {
      _ = try engine.cli.capture(plan.command)
    } catch {
      if (try? engine.cli.inventory().contains(where: { $0.id == id })) == false {
        engine.discardRuntimeFiles(id)
      }
      throw error
    }
  }

  private func attach(
    _ name: String, launch plan: Launch, inventory: [ContainerRecord], results: Results
  ) throws -> Run? {
    let id = plan.id
    let runID = plan.runID
    let config = job.model["services"][name]
    guard
      let created = inventory.first(where: {
        $0.id == id && owns($0, service: name) && $0.operationFinished
          && $0.labels[Label.runID] == runID && $0.raw["status"]["startedDate"].isNull
      })
    else { return nil }
    if name == job.name { try results.begin(created) }
    do {
      let mode: RunInput =
        config["stdin_open"].bool == true
        ? (config["tty"].bool == true ? .terminal : .pipe) : .closed
      let lease = try engine.project.claimAttachedRun(id, runID: runID)
      let output = try ServiceOutput(
        project: engine.project, record: created, mode: mode, logging: plan.logging)
      let flags = output.interactive ? ["--interactive"] : []
      let process = try engine.cli.process(["start", "--attach"] + flags + [id])
      let observation = Observation(engine: engine, instance: created, runID: runID)
      process.terminationHandler = { [wake, activity = observation.activity] _ in
        activity.end()
        wake.signal()
      }
      let mirrors = try plan.container.bindFileMirrors.map { try $0.observe() }
      try output.run(process)
      return Run(
        process: process, instance: created, output: output, observation: observation, lease: lease,
        hostNetworks: Set((plan.container.hosts?.networks ?? [:]).keys), mirrors: mirrors)
    } catch {
      _ = try? engine.deleteJobRun(created, inventory: inventory, cleanupFile: cleanupFile)
      return nil
    }
  }

  private func reconcile(
    _ run: inout Run, inventory: [ContainerRecord], finished: Bool, results: Results,
    finish: (JobOutcome, ContainerRecord?) throws -> Stage
  ) throws -> Stage {
    let matching = inventory.first {
      $0.isSameContainer(as: run.instance)
        && (run.instance.startIdentity == nil
          || engine.project.exitIdentity(for: $0) == run.instance.startIdentity)
    }
    let firstStart = run.instance.startIdentity == nil && matching?.startIdentity != nil
    if firstStart, let current = matching {
      if current.service == job.name { try results.begin(current) }
      do {
        try run.output?.markStarted(current)
      } catch {
        warn("cannot publish scheduled job output for \(current.id): \(error.localizedDescription)")
      }
    }
    if !run.hostNetworks.isEmpty, let matching {
      run.hostNetworks.formUnion(matching.hostChangeNetworks)
    }
    let readyToFinish = (finished || run.process == nil) && (matching?.operationFinished ?? true)
    if matching?.running != true, run.hosts != nil || firstStart || readyToFinish {
      let hosts = run.hosts
      hosts?.observer?.cancel()
      run.hosts = nil
      if !run.hostNetworks.isEmpty {
        engine.project.notifyHostChanges(on: run.hostNetworks)
        if readyToFinish { run.hostNetworks.removeAll() }
      }
      if hosts != nil { engine.refreshHosts(afterChangeTo: run.instance.id) }
    }
    if finished, let process = run.process {
      process.waitUntilExit()
      run.output?.finish(
        exitCode: process.terminationReason == .exit ? engine.cli.terminationCode(process) : nil)
      run.output = nil
      run.observation?.stop()
      run.observation = nil
    }
    guard let current = matching else {
      return run.process != nil && !finished ? .running(run) : try finish(.unavailable, nil)
    }
    func observing() throws -> Stage {
      var next = run
      if current.startIdentity != nil { next.instance = current }
      if current.running, current.startIdentity != nil, let runID = current.labels[Label.runID],
        run.process?.isRunning != false
      {
        if next.observation == nil {
          next.observation = Observation(engine: engine, instance: current, runID: runID)
        }
        if next.lease == nil {
          next.lease = try engine.project.claimAttachedRun(current.id, runID: runID)
        }
        if run.process == nil, next.nativeExit?.failed != false {
          next.nativeExit = NativeExit.observe([current.id: current], check: {})[current.id]
        }
        next.observation?.start(engine: engine, instance: current, process: run.process)
        if next.hosts == nil, let settings = ServiceHosts(current), !settings.networks.isEmpty {
          next.hostNetworks.formUnion(settings.networks.keys)
          next.hostNetworks.formUnion(current.hostChangeNetworks)
          let observer = engine.observeHosts(for: current) { [file, registration] in
            (try? Data(contentsOf: file)) == registration
          }
          next.hosts = PublishedHosts(observer: observer)
          engine.project.notifyHostChanges(for: current)
          engine.refreshHosts(afterChangeTo: current.id)
        }
      }
      return .running(next)
    }
    guard let process = run.process else {
      // A surviving guest can occupy its schedule, but Apple cannot attach to it again.
      guard current.operationFinished else { return try observing() }
      let recorded = engine.project.exitCode(for: current)
      let observed =
        recorded == nil ? run.nativeExit?.verifiedExitCode(for: current, check: {}) : nil
      let code = recorded ?? observed.map(Int.init)
      let outcome = JobOutcome(
        started: code != nil || engine.project.exitIdentity(for: current) != nil, code: code)
      if let observed, observed != 0 { engine.project.recordExit(observed, for: current) }
      let stage = try finish(outcome, current)
      if code == 0 {
        try engine.deleteJobRun(current, inventory: inventory, cleanupFile: cleanupFile)
      } else {
        engine.releaseFinishedModelRelay(current)
      }
      return stage
    }
    if finished {
      if current.operationFinished && engine.project.exitIdentity(for: current) == nil {
        let stage = try finish(.unavailable, nil)
        try engine.deleteJobRun(current, inventory: inventory, cleanupFile: cleanupFile)
        return stage
      }
      guard process.terminationReason == .exit else {
        if current.operationFinished { return try finish(.unavailable, nil) }
        return .running(
          Run(
            process: nil, instance: current, hosts: run.hosts, lease: run.lease,
            hostNetworks: run.hostNetworks, mirrors: run.mirrors))
      }
    }
    guard engine.project.exitIdentity(for: current) != nil else {
      return .running(run)
    }

    // The attached process can exit before the runtime publishes the stopped state.
    guard finished, current.operationFinished else {
      return try observing()
    }
    let code = engine.cli.terminationCode(process)
    let stage = try finish(JobOutcome(started: true, code: Int(code)), current)
    if code == 0 {
      try engine.deleteJobRun(current, inventory: inventory, cleanupFile: cleanupFile)
    } else {
      engine.project.recordExit(code, for: current)
      engine.releaseFinishedModelRelay(current)
    }
    return stage
  }
}
