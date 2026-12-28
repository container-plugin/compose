import Darwin
import Foundation
import Synchronization

extension Engine {
  var watchesExitStatus: Bool {
    options.has("abort-on-container-exit") || options.has("abort-on-container-failure")
      || options.has("exit-code-from")
  }

  func runForeground(
    _ services: [String], selected: [String], watchPlan: WatchPlan?,
    startup: (_ enroll: () -> Void) throws -> Void
  ) throws {
    let control = Engine(
      project: project, options: options, cli: cli.boundedControl(), session: session)
    let shutdownState = Mutex(ForegroundShutdown.idle)
    let exits = Mutex(
      watchesExitStatus
        ? ForegroundExits(control) {
          guard shutdownState.withLock({ !$0.interrupted && $0 != .detached }) else {
            throw CancellationError()
          }
        } : nil)
    let stop = ForegroundStop(engine: control, services: Set(selected))
    let stopError = Mutex<(any Error)?>(nil)
    let watchError = Mutex<(any Error)?>(nil)
    let stopping = DispatchGroup()
    let startupFinished = DispatchGroup()
    startupFinished.enter()
    let menu = InteractiveMenu()
    let requested = try project.order(options.arguments, dependencies: .none)
    let watcher = MenuWatch(engine: self, services: requested)
    let monitored = options.arguments.isEmpty && !services.isEmpty ? services : requested
    let monitorSeparately = !watchesExitStatus && Set(monitored) != Set(services)
    @Sendable func shutdown(_ cause: ForegroundShutdown.Cause) {
      let action = shutdownState.withLock {
        let action = $0.request(cause)
        if action == .graceful { watcher.cancel() }
        if action != nil { stopping.enter() }
        return action
      }
      guard let action else { return }
      if action == .graceful { menu.close() }
      DispatchQueue.global().async {
        defer { stopping.leave() }
        do {
          switch action {
          case .graceful:
            if cause == .signal {
              cli.stopping("Gracefully Stopping... press Ctrl+C again to force")
            }
            if cause == .exit { cli.stopping("Aborting on container exit...") }
            startupFinished.wait()
            watcher.close()
            try control.stopAttached(selected, stop: stop)
          case .force:
            cli.stopping("Forcefully Stopping...")
            startupFinished.wait()
            try stop.force()
          }
        } catch {
          stopError.withLock { $0 = $0 ?? error }
        }
      }
    }
    let signalQueue = DispatchQueue(label: "compose.foreground-signals")
    let openMenu = canOpenMenu
    let signals = openMenu ? [SIGINT, SIGTERM, SIGTSTP] : [SIGINT, SIGTERM]
    let sources = signals.map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
      let registered = DispatchSemaphore(value: 0)
      source.setRegistrationHandler { registered.signal() }
      source.setEventHandler {
        if number == SIGTSTP {
          menu.suspend()
        } else {
          for _ in 0..<min(source.data, 2) { shutdown(.signal) }
        }
      }
      source.activate()
      registered.wait()
      signal(number, { _ in })
      return source
    }
    defer {
      for source in sources { source.cancel() }
      signalQueue.sync {}
      for number in signals { signal(number, SIG_DFL) }
      menu.close()
      menu.waitForReader()
      watcher.close()
      session.watchExitUpdate.withLock { $0 = nil }
      stopping.wait()
    }

    session.foregroundStartup.withLock { check in
      check = { observingExits, snapshot in
        if observingExits && watchesExitStatus && !selected.isEmpty,
          shutdownState.withLock({ $0 == .idle })
        {
          try exits.withLock { exits in
            let inventory =
              try snapshot?.filter {
                $0.isWorkload(in: project.name) && !$0.oneOff
                  && $0.service.map(selected.contains) == true
              } ?? control.records(selected)
            exits?.enroll(inventory, duringStartup: true)
            _ = try exits?.observe(
              inventory: containerIndex(inventory), attachedExitFromSnapshot: snapshot != nil
            ) { shutdown(.exit) }
          }
        }
        guard shutdownState.withLock({ $0 == .idle }) else { throw CancellationError() }
      }
    }
    let startupResult = Result {
      defer {
        session.foregroundStartup.withLock { $0 = nil }
        session.release()
        startupFinished.leave()
      }
      try session.checkForegroundStartup()
      if options.has("wait") {
        try withStartupLogs(services, startup: startup)
      } else {
        try startup({})
      }
      try session.checkForegroundStartup()
    }
    let startupState = shutdownState.withLock { $0 }
    if startupState == .idle {
      try startupResult.get()
      if options.has("wait") { return }
    }
    if startupState == .idle, watchesExitStatus && !selected.isEmpty {
      let inventory = try control.records(selected)
      exits.withLock { $0?.enroll(inventory) }
    }
    if startupState == .idle {
      if watchesExitStatus && (watchPlan != nil || openMenu) {
        let services = Set(selected)
        session.watchExitUpdate.withLock { update in
          update = { change in
            switch change {
            case .beginStop(let record):
              guard shutdownState.withLock({ $0 == .idle }) else { throw CancellationError() }
              exits.withLock { $0?.beginStop(record) }
            case .endStop(let record, let signaled):
              exits.withLock { $0?.endStop(record, signaled: signaled) }
            case .retire(let record):
              guard shutdownState.withLock({ $0 == .idle }) else { throw CancellationError() }
              try exits.withLock { exits in
                try exits?.retire(record) { shutdown(.exit) }
              }
              guard shutdownState.withLock({ $0 == .idle }) else { throw CancellationError() }
            case .enroll(let record):
              guard let service = record.service, services.contains(service) else { return }
              exits.withLock { $0?.enroll([record]) }
            }
          }
        }
      }
      if let watchPlan {
        watcher.start(watchPlan) { error in watchError.withLock { $0 = error } }
      }
    }
    let help = "d Detach  w Toggle watch  l View logs  q Stop  h Help"
    if startupState == .idle, openMenu,
      menu.open(onKey: { key in
        guard shutdownState.withLock({ $0 == .idle }) else { return }
        do {
          switch key {
          case .detach:
            let accepted = shutdownState.withLock {
              guard $0 == .idle else { return false }
              $0 = .detached
              return true
            }
            if accepted { menu.close() }
          case .watch:
            try watcher.toggle()
          case .logs:
            guard !services.isEmpty else {
              warn("No services are attached")
              return
            }
            var flags = options.flags
            flags["tail"] = ["20"]
            let logs = options.nested("logs", arguments: services, flags: flags)
            try Engine(project: project, options: logs, cli: cli).showLogs(.menu)
          case .stop:
            shutdown(.menu)
          case .help, .question, .newline, .enter:
            warn(help)
          }
        } catch {
          warn(error.localizedDescription)
        }
      })
    {
      warn(help)
    }
    var activeReplica: String?
    func observeExits() throws -> LogMonitoring {
      if shutdownState.withLock({ $0 == .detached }) { return .followOutput }
      if let error = watchError.withLock({ $0 }) { throw error }
      if monitorSeparately {
        guard shutdownState.withLock({ $0 == .idle }) else { return .followOutput }
        if watcher.isApplyingChanges { return .waitForExit }
        if let activeReplica, project.isSupervisedOrRestarting(activeReplica) {
          return .waitForExit
        }
        activeReplica = try control.records(monitored).first {
          !$0.providerRelay && (!$0.operationFinished || project.isSupervisedOrRestarting($0.id))
        }?.id
        return activeReplica == nil && !watcher.isApplyingChanges ? .drain : .waitForExit
      }
      return try exits.withLock { exits in
        guard exits != nil else { return .followOutput }
        let waiting = try exits?.observe { shutdown(.exit) } == true || watcher.isApplyingChanges
        return waiting ? .waitForExit : .followOutput
      }
    }
    let attachment = Result {
      if startupState.interrupted { return }
      let logServices =
        startupState == .idle
        ? services
        : services.filter { service in
          exits.withLock { $0?.includesService(service) == true }
        }
      if logServices.isEmpty {
        let poll = DispatchSemaphore(value: 0)
        while stopError.withLock({ $0 == nil }), try observeExits() == .waitForExit {
          _ = poll.wait(timeout: .now() + .milliseconds(100))
        }
      } else {
        var flags = options.flags
        flags["follow"] = ["true"]
        let logs = options.nested("logs", arguments: logServices, flags: flags)
        try Engine(project: project, options: logs, cli: control.cli, session: session).showLogs(
          .attached,
          detached: {
            shutdownState.withLock { $0 == .detached } || stopError.withLock { $0 != nil }
          },
          waitingForRestart: { watcher.isApplyingChanges },
          observeExits: observeExits)
      }
    }
    stopping.wait()
    if shutdownState.withLock({ $0 == .detached }) { return }
    if shutdownState.withLock({ $0.interrupted }) {
      if let error = stopError.withLock({ $0 }) {
        cli.progressMode.reportError(error.localizedDescription)
      }
      throw ComposeError("", code: 130)
    }
    do {
      try attachment.get()
      if let error = stopError.withLock({ $0 }) { throw error }
    } catch {
      try exits.withLock { try $0?.result(message: error.localizedDescription) }
      throw error
    }
    try exits.withLock { try $0?.result() }
  }

  private func stopAttached(_ services: [String], stop controller: ForegroundStop) throws {
    guard !services.isEmpty else { return }
    let stop = options.nested("stop", arguments: services, flags: options.flags)
    let engine = Engine(project: project, options: stop, cli: cli)
    try engine.session.acquire(project.name, dryRun: cli.dryRun)
    defer { engine.session.release() }
    try engine.lifecycle(foregroundStop: controller)
  }
}

private enum ForegroundShutdown: Equatable {
  enum Cause { case exit, menu, signal }
  enum Action { case graceful, force }
  case idle, detached, stopping, interrupted, forced

  var interrupted: Bool { self == .interrupted || self == .forced }

  mutating func request(_ cause: Cause) -> Action? {
    switch (self, cause) {
    case (.idle, .signal):
      self = .interrupted
      return .graceful
    case (.idle, _):
      self = .stopping
      return .graceful
    case (.stopping, .signal):
      self = .interrupted
      return nil
    case (.interrupted, .signal):
      self = .forced
      return .force
    default:
      return nil
    }
  }
}

final class ForegroundStop: Sendable {
  private let engine: Engine
  private let services: Set<String>
  private let forcing = DispatchGroup()
  private let forced = DispatchGroup()

  init(engine: Engine, services: Set<String>) {
    self.engine = engine
    self.services = services
    forcing.enter()
    forced.enter()
  }

  deinit {
    if !isForcing {
      forcing.leave()
      forced.leave()
    }
  }

  func includes(_ record: ContainerRecord) -> Bool {
    record.isWorkload(in: engine.project.name) && !record.oneOff
      && record.service.map { services.contains($0) } == true
  }

  var isForcing: Bool { forcing.wait(timeout: .now()) == .success }

  func stop(_ record: ContainerRecord, signal: String, timeout: Int) throws {
    // Apple's native stop keeps the runtime lock throughout its grace period.
    // Signal the guest separately so a second interrupt can send KILL immediately.
    try engine.cli.report(.stop, .container(record.id)) {
      if !isForcing {
        try send(signal, to: record)
        let deadline = shutdownDeadline(timeout)
        while try running(record) {
          let remaining = deadline - ProcessInfo.processInfo.systemUptime
          if remaining <= 0 { break }
          if forcing.wait(timeout: .now() + min(remaining, 0.1)) == .success {
            break
          }
        }
      }
      if isForcing { forced.wait() }
      try send("KILL", to: record)
    }
  }

  func force() throws {
    forcing.leave()
    defer { forced.leave() }
    let running = try engine.records().filter { $0.running && includes($0) }
    let results = try engine.parallelMap(running, after: ParallelOrder(running.count)) { record in
      Result {
        try self.engine.cli.report(.kill, .container(record.id)) {
          try self.send("KILL", to: record)
        }
      }
    }
    for result in results { try result.get() }
  }

  private func running(_ record: ContainerRecord) throws -> Bool {
    guard let current = try engine.currentContainer(record) else { return false }
    return current.running && current.startIdentity == record.startIdentity
  }

  private func send(_ signal: String, to record: ContainerRecord) throws {
    guard try running(record) else { return }
    do {
      _ = try engine.cli.capture(["kill", "--signal", signal, "--", record.id])
    } catch {
      if try running(record) { throw error }
    }
  }
}

private struct ForegroundExits {
  let engine: Engine
  let requested: String?
  let abortOnlyOnFailure: Bool
  private let check: @Sendable () throws -> Void
  private var supervisors: [String: UUID] = [:]
  private var known: [String: ContainerRecord] = [:]
  private var pending: [ContainerRecord] = []
  private var independent: [String: NativeExit] = [:]
  private var stopping = Set<String>()
  private var finishedAttachments: [(ContainerRecord, AttachedStart, Date)] = []
  private var triggered = false
  private var captured = false
  private var code: Int32 = 0
  private var observed = Set<UUID>()
  private var lastSupervisedStatus: [String: Int32] = [:]

  init(_ engine: Engine, check: @escaping @Sendable () throws -> Void) {
    self.engine = engine
    self.check = check
    requested = engine.options.value("exit-code-from")
    abortOnlyOnFailure = engine.options.has("abort-on-container-failure")
  }

  mutating func enroll(_ records: [ContainerRecord], duringStartup: Bool = false) {
    let children = engine.session.attached.withLock { $0 }
    let completed = engine.session.jobs.withLock { $0 }
    let retired =
      duringStartup
      ? engine.session.foregroundRetirements.withLock { $0 }.filter {
        children[$0] == nil && completed[$0] == nil
      } : []
    pending.removeAll { retired.contains($0.id) }
    for id in retired {
      known[id] = nil
      supervisors[id] = nil
      independent[id] = nil
    }
    var candidates: [ContainerRecord] = []
    for record in records where !record.providerRelay && !retired.contains(record.id) {
      let id = record.id
      guard
        !record.operationFinished || engine.project.isSupervised(id)
          || children[id] != nil || completed[id] != nil
      else { continue }
      let supervisor = engine.project.supervisorToken(id)
      if let previous = known[id], previous.isSameContainer(as: record),
        (supervisor != nil && supervisor == supervisors[id])
          || previous.startIdentity == record.startIdentity
      {
        continue
      }
      known[id] = record
      supervisors[id] = supervisor
      independent[id] = nil
      pending.removeAll { $0.id == id }
      pending.append(record)
      if record.running { candidates.append(record) }
    }
    if !candidates.isEmpty,
      let observers = try? engine.observeIndependentExits(candidates, check: check)
    {
      independent.merge(observers) { _, new in new }
    }
  }

  private func monitors(_ record: ContainerRecord) -> Bool {
    guard let enrolled = known[record.id], enrolled.isSameContainer(as: record) else {
      return false
    }
    return enrolled.startIdentity == record.startIdentity
      || (supervisors[record.id] != nil
        && supervisors[record.id] == engine.project.supervisorToken(record.id))
  }

  mutating func beginStop(_ record: ContainerRecord) {
    if monitors(record) { stopping.insert(record.id) }
  }

  mutating func endStop(_ record: ContainerRecord, signaled: Bool) {
    guard stopping.remove(record.id) != nil, signaled, monitors(record) else { return }
    forget(record)
  }

  mutating func retire(_ record: ContainerRecord, abort: () -> Void) throws {
    guard monitors(record) else { return }
    _ = try observe(inventory: [record.id: record], only: record.id, abort: abort)
    if triggered { return }
    if record.operationFinished, pending.contains(where: { $0.id == record.id }),
      let child = engine.session.attached.withLock({ $0[record.id] }), !child.supervised,
      child.instance?.startIdentity == record.startIdentity
    {
      // Inventory can report the exit before the attached client returns its status.
      finishedAttachments.append((record, child, Date()))
    }
    forget(record)
  }

  private mutating func forget(_ record: ContainerRecord) {
    pending.removeAll { $0.id == record.id }
    known[record.id] = nil
    supervisors[record.id] = nil
    independent[record.id] = nil
    lastSupervisedStatus[record.id] = nil
    engine.session.jobs.withLock { $0[record.id] = nil }
  }

  func includesService(_ service: String) -> Bool {
    known.values.contains { $0.service == service }
  }

  mutating func observe(
    inventory: [String: ContainerRecord]? = nil, attachedExitFromSnapshot: Bool = false,
    only: String? = nil, abort: () -> Void
  ) throws -> Bool {
    let children = engine.session.attached.withLock { $0 }
    let completed = engine.session.jobs.withLock { $0 }
    var finished: [(id: String, service: String, code: Int32, time: Date)] = []
    var active: [ContainerRecord] = []
    var inventory = inventory
    for record in pending {
      if stopping.contains(record.id) || (only != nil && only != record.id) {
        active.append(record)
        continue
      }
      let code: Int32?
      var exited = record
      if let status = completed[record.id] {
        code = status
      } else if let start = children[record.id], !start.supervised {
        if start.process.isRunning {
          active.append(record)
          continue
        }
        code =
          (attachedExitFromSnapshot || only != nil)
          ? engine.attachedExit(start, observed: inventory?[record.id])
          : engine.attachedExit(start)
      } else {
        let supervisor = supervisors[record.id]
        let sameSupervisor =
          supervisor != nil && supervisor == engine.project.supervisorToken(record.id)
        if sameSupervisor && engine.project.isSupervised(record.id) {
          active.append(record)
          continue
        }
        if inventory == nil {
          inventory = try containerIndex(engine.records())
        }
        guard let current = inventory?[record.id], current.isSameContainer(as: record),
          current.startIdentity == record.startIdentity
            || (supervisor != nil
              && ObservedStart.read(current, in: engine.project)?.supervisor == supervisor)
        else {
          throw ComposeError("container \(record.id) changed during foreground monitoring")
        }
        if !current.operationFinished {
          active.append(record)
          continue
        }
        if let recorded = engine.project.exitCode(for: current).flatMap(Int32.init(exactly:)) {
          code = recorded
        } else if children[record.id] == nil, let observer = independent[record.id],
          !engine.project.isSupervisedOrRestarting(record.id)
        {
          code = try observer.verifiedExitCode(for: current, check: check)
        } else {
          code = nil
        }
        exited = current
      }
      independent[record.id] = nil
      guard code != nil || exited.startIdentity != nil else { continue }
      finished.append(
        (
          exited.id, exited.service ?? "", code ?? 0,
          engine.project.savedExit(for: exited)?.time ?? Date()
        ))
    }
    pending = active
    let events = try engine.project.supervisedExits(
      since: engine.session.startedAt, matching: supervisors)
    let fresh = events.filter { !stopping.contains($0.id) && !observed.contains($0.key) }
    observed.formIntersection(events.map(\.key))
    observed.formUnion(fresh.map(\.key))
    for event in fresh {
      lastSupervisedStatus[event.id] = event.code
    }
    var native = finished.filter { lastSupervisedStatus[$0.id] != $0.code }
    finishedAttachments.removeAll { [cli = engine.cli] record, child, time in
      guard !child.process.isRunning else { return false }
      native.append((record.id, record.service ?? "", cli.terminationCode(child.process), time))
      return true
    }
    let exits = native + fresh.map { ($0.id, $0.service, $0.code, $0.time) }
    for (_, service, status, _) in exits.sorted(by: { $0.time < $1.time }) {
      if !triggered && (!abortOnlyOnFailure || status != 0) {
        triggered = true
        code = status
        abort()
      }
      if !captured, service == requested {
        captured = true
        code = status
      }
    }
    return !pending.isEmpty || !finishedAttachments.isEmpty
  }

  func result(message: String = "") throws {
    if code != 0 { throw ComposeError(message, code: code) }
  }
}
