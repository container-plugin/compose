import CommandProcess
import Darwin
import Dispatch
import Foundation
import Synchronization

extension Engine {
  func attachOutput(to container: ContainerRecord) throws {
    guard !container.paused else { throw ComposeError("cannot attach to a paused container") }
    if cli.dryRun { throw ComposeError("interactive run is not supported in dry-run mode") }
    var keys = try DetachKeys(options.value("detach-keys"))
    let observed =
      try project.isLogSupervised(container)
      ? managedLogStart(container, supervised: true) : nil
    if let observed, observed.instance != container.startIdentity {
      throw ComposeError("container \(container.id) restarted during attachment; retry attach")
    }
    let terminal =
      observed?.terminal ?? container.raw["configuration"]["initProcess"]["terminal"].bool ?? false
    if !options.has("no-stdin"), terminal, isatty(STDIN_FILENO) != 1 {
      throw ComposeError(
        "cannot attach stdin to a TTY-enabled container because stdin is not a terminal")
    }
    if !options.has("no-stdin"), !container.oneOff, observed == nil,
      project.serviceSettings(for: container)?.input == true
    {
      throw ComposeError(
        "Apple container cannot attach stdin to this start. Use --no-stdin or recreate the service with stdin_open: true"
      )
    }
    var input = options.has("no-stdin") ? nil : observed?.input
    let cancellation: Set<Int32> = [SIGINT, SIGTERM]
    let ignoredWithoutProxy: Set<Int32> = [SIGALRM, SIGUSR1, SIGUSR2, SIGVTALRM]
    let signals: [Int32: String] = [
      SIGHUP: "HUP", SIGINT: "INT", SIGQUIT: "QUIT", SIGALRM: "ALRM", SIGTERM: "TERM",
      SIGTSTP: "TSTP", SIGCONT: "CONT", SIGTTIN: "TTIN", SIGTTOU: "TTOU", SIGIO: "IO",
      SIGVTALRM: "VTALRM", SIGWINCH: "WINCH", SIGUSR1: "USR1", SIGUSR2: "USR2",
    ]
    let proxy = !terminal && operationFlag("sig-proxy", default: true)
    let watched = proxy ? Set(signals.keys) : cancellation
    // EVFILT_SIGNAL records even ignored signals before delivery, without a queued callback.
    let queue = kqueue()
    guard queue >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(queue) }
    let ignored = proxy ? [] : ignoredWithoutProxy
    let handlers = watched.union(ignored).map {
      ($0, signal($0, cancellation.contains($0) ? SIG_IGN : { _ in }))
    }
    defer { for (number, previous) in handlers { signal(number, previous) } }
    for number in watched {
      var event = kevent64_s()
      event.ident = UInt64(number)
      event.filter = Int16(EVFILT_SIGNAL)
      event.flags = UInt16(EV_ADD | EV_CLEAR)
      guard kevent64(queue, &event, 1, nil, 0, 0, nil) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }
    func forwardSignals() throws { try receiveSignals(wait: 0) }
    func receiveSignals(wait milliseconds: Int) throws {
      var timeout = timespec(tv_sec: 0, tv_nsec: milliseconds * 1_000_000)
      while true {
        var event = kevent64_s()
        let count = kevent64(queue, nil, 0, &event, 1, 0, &timeout)
        timeout = timespec()
        if count == 0 { return }
        if count < 0 {
          if errno == EINTR { continue }
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let number = Int32(event.ident)
        if proxy, let name = signals[number] {
          do {
            if let current = try currentContainer(container), current.running,
              current.startIdentity == container.startIdentity
            {
              _ = try cli.capture(["kill", "--signal", name, "--", container.id])
            }
          } catch {
            let message = "could not forward SIG\(name) to \(container.id): \(error)"
            cli.progressWarning(message, resource: .container(container.id), text: message)
          }
        }
        if cancellation.contains(number) { throw ComposeError("", code: 128 + number) }
      }
    }
    if let observed {
      let live = try LiveLog(directory: project.runtimeFiles(container.id), start: observed.output)
      var output = LogReader(live: live)
      var attached: AttachedInput?
      var dimensions = AttachmentTerminal(container: container, start: observed)
      defer { attached?.close() }
      var enrolled = false
      var finishedOutput = false
      var status: Int32?
      while true {
        let active = project.isLogSupervised(container)
        let done = !active || ObservedStart.read(container, in: project) != observed
        try output.read { chunk in
          guard !finishedOutput, observed.output == nil || chunk.start == observed.output else {
            return
          }
          enrolled = true
          if chunk.finished == true {
            finishedOutput = true
            status = chunk.exitCode
            return
          }
          let target = chunk.error ? FileHandle.standardError : FileHandle.standardOutput
          try target.write(contentsOf: chunk.bytes)
        }
        if let status {
          if status != 0 { throw ComposeError("", code: status) }
          return
        }
        if done {
          guard enrolled else {
            throw ComposeError("container \(container.id) changed during attachment; retry attach")
          }
          if let current = try currentContainer(container),
            current.startIdentity == container.startIdentity,
            let status = project.exitCode(for: current), status != 0,
            ObservedStart.read(current, in: project) == observed
          {
            throw ComposeError("", code: Int32(status))
          }
          return
        }
        enrolled = true
        if let token = input, !finishedOutput {
          input = nil
          attached = try AttachedInput(
            file: project.inputFile(container.id, token), terminal: terminal, record: container)
        }
        try forwardSignals()
        dimensions?.update(in: project, cli: cli)
        if let attached, attached.active {
          if try attached.pump(keys: &keys) { return }
        } else {
          try receiveSignals(wait: 80)
        }
      }
    }
    let source = OperationLogSource(
      record: container, options: ["logs", "-n", "0"], prefix: "", following: true)
    let stream = try OperationLogStream(source, cli: cli, directOutput: true)
    let observer = try observeIndependentExits([container], check: forwardSignals)[container.id]
    var nextActiveCheck = ContinuousClock.now + .milliseconds(300)
    while try stream.update() {
      if .now >= nextActiveCheck {
        guard
          let current = try cli.supervisionInventory(check: forwardSignals)
            .first(where: { $0.id == container.id }), current.running,
          current.isSameContainer(as: container),
          current.raw["status"]["startedDate"] == container.raw["status"]["startedDate"],
          try observer?.stillRunning(current, check: forwardSignals) != false
        else { break }
        nextActiveCheck = .now + .milliseconds(300)
      }
      try receiveSignals(wait: 40)
    }
    try forwardSignals()
    if let code = try observer?.exitCode(check: forwardSignals), code != 0 {
      throw ComposeError("", code: code)
    }
  }

  func withStartupLogs(
    _ services: [String], startup: (_ enroll: () -> Void) throws -> Void
  ) throws {
    guard !services.isEmpty else { return try startup({}) }
    let ready = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let complete = Mutex(false)
    let logError = Mutex<(any Error)?>(nil)
    var flags = options.flags
    flags["follow"] = ["true"]
    let logs = options.nested("logs", arguments: services, flags: flags)
    let engine = Engine(project: project, options: logs, cli: cli, session: session)
    var started = false
    func enroll() {
      started = true
      DispatchQueue.global().async {
        var enrolled = false
        defer {
          if !enrolled { ready.signal() }
          finished.signal()
        }
        do {
          try engine.showLogs(
            .attached, startupComplete: { complete.withLock { $0 } },
            enrolled: {
              enrolled = true
              ready.signal()
            })
        } catch {
          logError.withLock { $0 = error }
        }
      }
      ready.wait()
    }
    let result = Result { try startup(enroll) }
    if started {
      complete.withLock { $0 = true }
      finished.wait()
    }
    try result.get()
    if let error = logError.withLock({ $0 }) { throw error }
  }

  enum LogInvocation { case standalone, attached, menu }
  enum LogMonitoring { case followOutput, waitForExit, drain }

  func showLogs(
    _ invocation: LogInvocation = .standalone, detached: () -> Bool = { false },
    waitingForRestart: () -> Bool = { false },
    observeExits: () throws -> LogMonitoring = { .followOutput },
    startupComplete: (() -> Bool)? = nil, enrolled: () -> Void = {}
  ) throws {
    let attaching = invocation == .attached
    let liveSince = startupComplete != nil ? Date() : (attaching ? session.startedAt : nil)
    let window = try LogWindow(options: options, liveSince: liveSince)
    let index = try operationIndex()
    let requested = options.arguments
    if index != 0 && requested.count != 1 {
      throw ComposeError("--index requires one service to be selected")
    }
    var args = ["logs"]
    if let count = window.tail {
      args += ["-n", String(count)]
    }
    let attachable = project.services.filter { $0.value["attach"].bool != false }
    let implicit = attachable.isEmpty ? project.services : attachable
    func selected() throws -> [ContainerRecord]? {
      let records: [ContainerRecord]
      if startupComplete != nil {
        guard let inventory = try? cli.supervisionInventory(timeout: 1, check: {}) else {
          return nil
        }
        records = inventory.filter {
          $0.isWorkload(in: project.name) && !$0.oneOff
            && $0.service.map(requested.contains) == true
        }.sorted { ($0.service ?? "", $0.index, $0.id) < ($1.service ?? "", $1.index, $1.id) }
      } else if project.files.isEmpty {
        records = try operationRecords(requested, includeOneOff: true).filter {
          !$0.oneOff || $0.scheduled
        }
      } else {
        records = try operationRecords(requested)
      }
      return records.filter { container in
        guard container.matchesOperationIndex(index) else { return false }
        guard requested.isEmpty && !project.files.isEmpty else { return true }
        return container.service.map { implicit[$0] != nil } ?? false
      }
    }
    let following = operationFlag("follow")
    let discovers = following && (!attaching || startupComplete != nil)
    let revision = discovers ? project.eventRevision : nil
    let containers = try selected() ?? []
    if containers.isEmpty && index != 0 {
      throw ComposeError(
        "service \(String(reflecting: requested[0])) is not running container #\(index)")
    }
    guard !window.bounds.isEmpty, attaching || !containers.isEmpty else { return }
    func label(_ container: ContainerRecord) -> String {
      let prefix = project.name + "-"
      return container.id.hasPrefix(prefix)
        ? String(container.id.dropFirst(prefix.count)) : container.id
    }
    let width = containers.map { label($0).count }.max() ?? 0
    let terminal = isatty(STDOUT_FILENO) == 1
    let colorAllowed = ProcessInfo.processInfo.environment["NO_COLOR"]?.isEmpty ?? true
    let ansi = options.value("ansi") ?? "auto"
    let color =
      colorAllowed && !operationFlag("no-color")
      && (ansi == "always" || (ansi == "auto" && terminal))
    let colors = [36, 33, 32, 35, 34, 31]
    func logPrefix(_ container: ContainerRecord, _ offset: Int) -> String {
      if operationFlag("no-log-prefix") { return "" }
      let name = label(container)
      let column = name + String(repeating: " ", count: max(0, width - name.count)) + "  | "
      return color ? "\u{1B}[\(colors[offset % colors.count])m\(column)\u{1B}[0m" : column
    }
    let interrupt = Mutex<Int32?>(nil)
    let timer = DispatchSemaphore(value: 0)
    let signals: [Int32] = invocation == .standalone && !cli.dryRun ? [SIGINT, SIGTERM] : []
    let handlers = signals.map { number in
      let handler = DispatchSource.makeSignalSource(signal: number, queue: .global())
      let registered = DispatchSemaphore(value: 0)
      handler.setRegistrationHandler { registered.signal() }
      handler.setEventHandler {
        interrupt.withLock { $0 = number }
        timer.signal()
      }
      handler.activate()
      registered.wait()
      return (handler, signal(number, { _ in }))
    }
    defer {
      for (handler, previous) in handlers {
        handler.cancel()
        signal(Int32(handler.handle), previous)
      }
    }
    func checkInterruption() throws {
      if let number = interrupt.withLock({ $0 }) { throw ComposeError("", code: 128 + number) }
    }

    var managed: [ManagedLog] = []
    var pending: [String: PendingLogStart] = [:]
    var sources: [OperationLogSource] = []
    for (offset, container) in containers.enumerated() {
      try checkInterruption()
      let prefix = logPrefix(container, offset)
      let logging = try container.scheduled && !cli.dryRun ? project.runLogging(container) : nil
      let supervised =
        container.scheduled
        ? logging != nil && project.isLogSupervised(container)
        : project.isLogSupervised(container)
      let follow =
        following && (container.running || supervised || project.isRestarting(container.id))
      if attaching, let live = session.liveLogs.withLock({ $0.removeValue(forKey: container.id) }) {
        managed.append(ManagedLog(id: container.id, live: live, prefix: prefix, window: window))
        continue
      }
      if !cli.dryRun {
        if startupComplete != nil && !follow {
          let start = ObservedStart.read(container, in: project)
          pending[container.id] =
            project.needsSupervisor(container.id)
            ? .nextStart(container, start?.supervisor) : .native(container)
          continue
        }
        let start =
          try container.scheduled && logging == nil
          ? nil
          : managedLogStart(
            container, supervised: supervised, waitForPublication: !discovers)
        if try logging?.disabled ?? start?.disabled ?? project.serviceLoggingDisabled(container.id)
        {
          if attaching && supervised {
            let live = try LiveLog(directory: project.runtimeFiles(container.id))
            managed.append(ManagedLog(id: container.id, live: live, prefix: prefix, window: window))
          } else if !attaching {
            let reason = "Configured logging driver does not support reading"
            cli.progressWarning(
              "Can't retrieve logs for \(container.id): configured logging driver does not support reading",
              resource: .container(container.id), text: reason)
          }
          continue
        }
        if start == nil {
          if discovers && supervised { pending[container.id] = .publishing }
          if logging != nil || pending[container.id] != nil { continue }
        }
        if let start {
          if !attaching && following && !follow {
            pending[container.id] = .nextStart(container, start.supervisor)
          }
          managed.append(
            try ManagedLog(
              project: project, record: container, prefix: prefix, window: window, following: follow
            ))
          continue
        }
      }
      if !attaching && following && !follow && !cli.dryRun {
        pending[container.id] = .native(container)
      }
      if !cli.dryRun {
        // Apple can reload a stopped guest without its start date while retaining its log.
        if container.operationState == "created", !follow, window.requiresTimestamps,
          try !hasNativeLogOutput(container.id, check: checkInterruption)
        {
          continue
        }
        try window.validateNativeOutput(for: container.id)
      }
      let nativeOptions = startupComplete != nil ? args + ["-n", "0"] : args
      sources.append(
        OperationLogSource(
          record: container, options: nativeOptions, prefix: prefix, following: follow))
    }
    if startupComplete != nil, sources.contains(where: { $0.record.running }),
      let status = try? cli.supervisionJSON(
        ["system", "status", "--format", "json"], timeout: 1, check: {}),
      let root = status["paths"]["appRoot"].string, root.hasPrefix("/")
    {
      let directory = URL(fileURLWithPath: root, isDirectory: true)
        .appendingPathComponent("containers", isDirectory: true)
      for index in sources.indices where sources[index].record.running {
        sources[index].startupLogDirectory = directory
        sources[index].useNativeInventory = status["server"]["appName"] == "container-apiserver"
      }
    }
    if cli.dryRun {
      for source in sources { try cli.run(source.arguments) }
    } else if following {
      let discovery = LogDiscovery(
        revision: revision, pending: pending, selected: selected,
        prefix: logPrefix, window: window, nativeOptions: args,
        startupSession: startupComplete != nil ? session : nil)
      try followOperationLogs(
        sources, managed: managed, until: window.bounds.until?.date, attaching: attaching,
        engine: self, discovery: discovers ? discovery : nil,
        detached: detached, waitingForRestart: waitingForRestart, observeExits: observeExits,
        startupComplete: startupComplete, enrolled: enrolled, timer: timer, check: checkInterruption
      )
    } else {
      for var log in managed {
        try checkInterruption()
        try log.read(final: true) { line, _ in
          try FileHandle.standardOutput.write(contentsOf: line)
        }
      }
      for source in sources {
        try checkInterruption()
        let stream = try OperationLogStream(source, cli: cli)
        while true {
          try checkInterruption()
          if try !stream.update() { break }
          stream.waitForOutput()
        }
      }
    }
  }

  private func hasNativeLogOutput(_ id: String, check: () throws -> Void) throws -> Bool {
    guard
      let probe = try SupervisedCommand.capture(
        cli.process(["logs", "-n", "1", id]), outputLimit: 1, timeout: 5, stderr: .standardError,
        check: check)
    else {
      throw ComposeError("container logs exceeded its supervision timeout")
    }
    guard probe.status == 0 else { throw ComposeError("", code: probe.status) }
    return !probe.output.isEmpty
  }

  private func managedLogStart(
    _ record: ContainerRecord, supervised: Bool, waitForPublication: Bool = true
  ) throws -> ObservedStart? {
    func eligible(_ record: ContainerRecord, supervised: Bool) -> Bool {
      !record.running || supervised || project.savedExit(for: record) != nil
    }
    if let start = ObservedStart.read(record, in: project) {
      return eligible(record, supervised: supervised) ? start : nil
    }
    guard waitForPublication else { return nil }
    if record.oneOff {
      guard supervised, let ready = try project.runOutputLock(record, publishing: false) else {
        return nil
      }
      defer { try? ready.close() }
      return ObservedStart.read(record, in: project)
    }
    guard project.needsSupervisor(record.id) else { return nil }
    // A restart can publish a new native start and its log metadata between these reads.
    return try project.withServiceLock(record.id) {
      guard let current = try currentContainer(record),
        eligible(current, supervised: project.isSupervised(current.id))
      else { return nil }
      return ObservedStart.read(current, in: project)
    }
  }
}

private enum PendingLogStart {
  case nextStart(ContainerRecord, UUID?)
  case publishing
  case native(ContainerRecord)
}

private struct LogDiscovery {
  var revision: ino_t?
  var pending: [String: PendingLogStart]
  let selected: () throws -> [ContainerRecord]?
  let prefix: (ContainerRecord, Int) -> String
  let window: LogWindow
  let nativeOptions: [String]
  let startupSession: Session?
  var idle: [String: ManagedLog] = [:]
  var nextInventoryCheck = ContinuousClock.now + .milliseconds(500)

  mutating func refresh(
    _ logs: inout [ManagedLog], replaying: Set<String>, project: Project, final: Bool
  ) throws -> [OperationLogSource] {
    let current = project.eventRevision
    let changed = revision != current
    guard final || changed || (!pending.isEmpty && .now >= nextInventoryCheck) else { return [] }
    nextInventoryCheck = .now + .milliseconds(500)
    guard let records = try selected() else { return [] }
    revision = current
    let present = Set(records.map(\.id))
    idle = idle.filter { present.contains($0.key) && $0.value.current }
    pending = pending.filter { present.contains($0.key) || project.isRestarting($0.key) }
    let active = Set(logs.filter(\.current).map(\.id))
    var sources: [OperationLogSource] = []
    for (offset, record) in records.enumerated() {
      let id = record.id
      guard final || changed || pending[id] != nil else { continue }
      let logging = try record.scheduled ? project.runLogging(record) : nil
      let supervised = (!record.scheduled || logging != nil) && project.isLogSupervised(record)
      let start = record.scheduled && logging == nil ? nil : ObservedStart.read(record, in: project)
      if let live = startupSession?.liveLogs.withLock({ $0.removeValue(forKey: id) }) {
        logs.append(ManagedLog(id: id, live: live, prefix: prefix(record, offset), window: window))
        pending.removeValue(forKey: id)
        continue
      }
      if logging == nil, case .native(let previous) = pending[id] {
        if replaying.contains(id) { continue }
        if try project.serviceLoggingDisabled(id) {
          pending.removeValue(forKey: id)
          continue
        }
        if record.operationFinished {
          let started = record.raw["status"]["startedDate"]
          let sameStart =
            record.isSameContainer(as: previous) && started == previous.raw["status"]["startedDate"]
          if started.isNull || sameStart {
            pending[id] = .native(record)
            continue
          }
        }
        if !supervised && start == nil {
          try window.validateNativeOutput(for: id)
          // Apple truncates the workload log at bootstrap.
          sources.append(
            OperationLogSource(
              record: record, options: nativeOptions, prefix: prefix(record, offset),
              following: !final && !record.operationFinished))
          pending.removeValue(forKey: id)
          continue
        }
      }
      if logging?.disabled == true {
        pending.removeValue(forKey: id)
        continue
      }
      if record.operationState == "created", project.needsSupervisor(id) {
        if try startupSession != nil || !project.serviceLoggingDisabled(id) {
          pending[id] = .nextStart(record, nil)
        } else {
          pending.removeValue(forKey: id)
        }
        continue
      }
      // Native inventory can expose a short-lived start before its observer publishes the log.
      if supervised && start == nil {
        pending[id] = .publishing
        continue
      }
      if case .nextStart(let previous, let supervisor) = pending[id],
        !record.running, record.isSameContainer(as: previous),
        record.startIdentity == previous.startIdentity, start?.supervisor == supervisor
      {
        continue
      }
      pending.removeValue(forKey: id)
      guard !active.contains(id), let start else { continue }
      if start.disabled {
        if startupSession != nil && supervised {
          let live = try LiveLog(directory: project.runtimeFiles(id))
          logs.append(
            ManagedLog(id: id, live: live, prefix: prefix(record, offset), window: window))
        }
        continue
      }
      if let reader = idle.removeValue(forKey: id) {
        logs.append(reader)
      } else {
        logs.insert(
          try ManagedLog(
            project: project, record: record, prefix: prefix(record, offset),
            window: window, following: true), at: 0)
      }
    }
    return sources
  }
}

private struct OperationLogSource {
  let record: ContainerRecord
  let options: [String]
  let prefix: String
  let following: Bool
  var startupLogDirectory: URL? = nil
  var useNativeInventory = false

  var arguments: [String] {
    options + (following ? ["--follow"] : []) + [record.id]
  }
}

private final class OperationLogStream {
  let source: OperationLogSource
  private let output: FileHandle?
  private let group: ProcessGroup?
  private let prefix: Data
  private var pending = Data()
  private var ended = false
  private var startupAnchor = Data()
  private var startupEnd: UInt64?

  var readsStartupLog: Bool { group == nil }

  init(_ source: OperationLogSource, cli: AppleCLI, directOutput: Bool = false) throws {
    self.source = source
    prefix = Data(source.prefix.utf8)
    if let directory = source.startupLogDirectory,
      let file = Self.openStartupLog(source.record.id, in: directory)
    {
      let offset = try file.seekToEnd()
      output = file
      group = nil
      startupAnchor = try Self.readStartupAnchor(file, before: offset)
      return
    }
    let command = try cli.process(source.arguments)
    if directOutput {
      output = nil
      ended = true
      group = try ProcessGroup(command)
      return
    }
    let pipe = Pipe()
    let output = pipe.fileHandleForReading
    let writer = pipe.fileHandleForWriting
    guard fcntl(output.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
      throw Self.launchError(errno)
    }
    self.output = output
    group = try ProcessGroup(command, output: writer)
    try? writer.close()
  }

  func update() throws -> Bool {
    guard let group else { return false }
    if let exit = try group.pollExit() {
      try drain()
      if exit.code != 0 { throw ComposeError("", code: exit.code) }
      return false
    }
    for _ in 0..<16 where !ended {
      if try readChunk() == 0 { break }
    }
    return true
  }

  func waitForOutput() {
    var ready = pollfd(
      fd: ended ? -1 : output?.fileDescriptor ?? -1, events: Int16(POLLIN), revents: 0)
    _ = poll(&ready, 1, 40)
  }

  func finish() throws {
    group?.stop()
    try drain()
  }

  private func drain() throws {
    while !ended, try readChunk() > 0 {}
    try flushPending()
  }

  func flushPending() throws {
    if !pending.isEmpty {
      pending.append(0x0a)
      try FileHandle.standardOutput.write(contentsOf: prefix + pending)
      pending.removeAll()
    }
  }

  func matchesStartupLog() -> Bool {
    guard let output, let directory = source.startupLogDirectory,
      let current = Self.openStartupLog(source.record.id, in: directory)
    else { return false }
    var attached = stat()
    var named = stat()
    return fstat(output.fileDescriptor, &attached) == 0
      && fstat(current.fileDescriptor, &named) == 0
      && attached.st_dev == named.st_dev && attached.st_ino == named.st_ino
  }

  func sampleStartupLog(completed: Bool) throws -> Data? {
    guard let output else { return nil }
    let offset = try output.offset()
    let end = try output.seekToEnd()
    try output.seek(toOffset: offset)
    if completed && startupEnd == nil { startupEnd = end }
    guard end >= offset, end >= (startupEnd ?? offset) else { return nil }
    let count = Int(min(512 * 1024, (startupEnd ?? end) - offset))
    guard count > 0 else { return Data() }
    guard let data = try output.read(upToCount: count), !data.isEmpty else { return nil }
    // Apple reports start dates at second precision, and a restart can reuse the same inode.
    guard try Self.readStartupAnchor(output, before: offset) == startupAnchor else { return nil }
    return data
  }

  func relayStartupLog(_ data: Data) throws -> Bool {
    guard let output else { return false }
    let offset = try output.offset() + UInt64(data.count)
    try output.seek(toOffset: offset)
    startupAnchor = Data((startupAnchor + data.suffix(64)).suffix(64))
    try relay(data)
    return startupEnd.map { offset < $0 } ?? true
  }

  private static func readStartupAnchor(_ file: FileHandle, before offset: UInt64) throws -> Data {
    let count = min(64, offset)
    guard count > 0 else {
      try file.seek(toOffset: offset)
      return Data()
    }
    try file.seek(toOffset: offset - count)
    let data = try file.read(upToCount: Int(count)) ?? Data()
    try file.seek(toOffset: offset)
    return data
  }

  private func readChunk() throws -> Int {
    guard let output else { return 0 }
    var bytes = [UInt8](repeating: 0, count: 32 * 1024)
    var size: Int
    repeat {
      size = Darwin.read(output.fileDescriptor, &bytes, bytes.count)
    } while size < 0 && errno == EINTR
    if size > 0 {
      try relay(bytes.prefix(size))
      return size
    }
    if size == 0 {
      ended = true
    } else if errno != EAGAIN {
      throw Self.launchError(errno)
    }
    return 0
  }

  private func relay(_ bytes: some Sequence<UInt8>) throws {
    pending.append(contentsOf: bytes)
    var start = pending.startIndex
    while let newline = pending[start...].firstIndex(of: 0x0a) {
      let end = pending.index(after: newline)
      try FileHandle.standardOutput.write(contentsOf: prefix + pending[start..<end])
      start = end
    }
    pending.removeSubrange(..<start)
  }

  private static func openStartupLog(_ id: String, in directory: URL) -> FileHandle? {
    guard !id.contains("/"), id != ".", id != ".." else { return nil }
    let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    let root = open(directory.path, directoryFlags)
    guard root >= 0 else { return nil }
    defer { close(root) }
    let bundle = openat(root, id, directoryFlags)
    guard bundle >= 0 else { return nil }
    defer { close(bundle) }
    let fd = openat(bundle, "stdio.log", O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    var attributes = stat()
    guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
      attributes.st_uid == geteuid(), attributes.st_nlink == 1
    else {
      close(fd)
      return nil
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  private static func launchError(_ code: Int32) -> ComposeError {
    ComposeError("cannot supervise native logs: \(String(cString: strerror(code)))")
  }
}

private func followOperationLogs(
  _ sources: [OperationLogSource], managed: [ManagedLog], until: Date?, attaching: Bool,
  engine: Engine, discovery: LogDiscovery?,
  detached: () -> Bool,
  waitingForRestart: () -> Bool, observeExits: () throws -> Engine.LogMonitoring,
  startupComplete: (() -> Bool)?, enrolled: () -> Void,
  timer: DispatchSemaphore, check: () throws -> Void
) throws {
  var sources = sources
  var enrolledStarts: [String: NativeStart]?
  if let directory = sources.first(where: \.useNativeInventory)?.startupLogDirectory {
    let records = try containerIndex(sources.filter(\.useNativeInventory).map(\.record))
    enrolledStarts = try NativeStart.read(
      records, root: directory.deletingLastPathComponent(), timeout: 1, check: check)
    if let enrolledStarts {
      sources.removeAll { $0.useNativeInventory && enrolledStarts[$0.record.id] == nil }
    } else {
      for index in sources.indices { sources[index].startupLogDirectory = nil }
    }
  }
  var streams = try sources.map {
    try check()
    return try OperationLogStream($0, cli: engine.cli)
  }
  var logs = managed
  var discovery = discovery
  let nativeSources = streams.filter(\.readsStartupLog).map(\.source)
  let original = try containerIndex(nativeSources.map(\.record))
  func currentStarts(timeout: Double) -> Set<String>? {
    guard timeout > 0 else { return nil }
    if let source = nativeSources.first, source.useNativeInventory,
      let directory = source.startupLogDirectory
    {
      guard
        let current = NativeStart.read(
          original, root: directory.deletingLastPathComponent(), timeout: timeout, check: {})
      else { return nil }
      return Set(current.keys.filter { current[$0] == enrolledStarts?[$0] })
    }
    guard let inventory = try? engine.cli.supervisionInventory(timeout: timeout, check: {})
    else { return nil }
    return Set(
      inventory.compactMap { record in
        guard let prior = original[record.id], record.isSameContainer(as: prior),
          let started = prior.raw["status"]["startedDate"].string,
          started == record.raw["status"]["startedDate"].string
        else { return nil }
        return record.id
      })
  }
  if !nativeSources.isEmpty, let current = currentStarts(timeout: 1) {
    streams.removeAll {
      $0.readsStartupLog && (!current.contains($0.source.record.id) || !$0.matchesStartupLog())
    }
  }
  enrolled()
  var nativeDrainDeadline: ContinuousClock.Instant?
  func relaySamplesFromEnrolledStarts(expired: Bool, completed: Bool, drained: Bool) throws {
    var startupSamples: [(Int, Data?)] = []
    for index in streams.indices.reversed() where streams[index].readsStartupLog {
      let data = try expired ? nil : streams[index].sampleStartupLog(completed: completed)
      if completed || data?.isEmpty != true { startupSamples.append((index, data)) }
    }
    let budget =
      nativeDrainDeadline.map { min(1, ContinuousClock.now.duration(to: $0) / .seconds(1)) } ?? 1
    let current =
      startupSamples.contains { $0.1?.isEmpty == false }
      ? currentStarts(timeout: budget) : nil
    for (index, data) in startupSamples {
      let stream = streams[index]
      if let data, !data.isEmpty, let current, current.contains(stream.source.record.id),
        stream.matchesStartupLog(),
        try stream.relayStartupLog(data)
      {
        continue
      }
      if data?.isEmpty == false && current == nil && !drained { continue }
      try streams.remove(at: index).flushPending()
    }
  }
  var nextActiveCheck = ContinuousClock.now + .milliseconds(250)
  // Apple's follower tails a file and stays alive after the guest exits.
  while true {
    try check()
    if detached() { return }
    let expired = until.map { $0 <= Date() } ?? false
    let monitoring = try observeExits()
    let completed = startupComplete?() == true || monitoring == .drain
    let final = completed && nativeDrainDeadline == nil
    if final { nativeDrainDeadline = .now + .seconds(2) }
    let drained = nativeDrainDeadline.map { $0 <= .now } ?? false
    try relaySamplesFromEnrolledStarts(expired: expired, completed: completed, drained: drained)
    for index in streams.indices.reversed() where !streams[index].readsStartupLog {
      if expired || drained || (completed && streams[index].source.following) {
        try streams.remove(at: index).finish()
      } else if try !streams[index].update() {
        streams.remove(at: index)
      }
    }
    if !expired && (!completed || final) {
      let replaying = Set(streams.lazy.filter { !$0.source.following }.map { $0.source.record.id })
      if let started = try discovery?.refresh(
        &logs, replaying: replaying, project: engine.project, final: final),
        !started.isEmpty
      {
        for source in started { streams.append(try OperationLogStream(source, cli: engine.cli)) }
        nextActiveCheck = .now + .milliseconds(250)
      }
    }
    for index in logs.indices.reversed() {
      let id = logs[index].id
      let current = logs[index].current
      let finished =
        expired || completed
        || (!waitingForRestart() && discovery?.pending[id] == nil
          && (!current || !logs[index].isSupervised(in: engine.project))
          && !engine.project.isRestarting(id))
      try logs[index].read(final: finished) { line, error in
        let destination =
          attaching && error ? FileHandle.standardError : FileHandle.standardOutput
        try destination.write(contentsOf: line)
      }
      if finished {
        let reader = logs.remove(at: index)
        if current { discovery?.idle[id] = reader }
      }
    }
    if expired || (completed && streams.isEmpty) { return }
    if startupComplete == nil && monitoring != .waitForExit && streams.isEmpty && logs.isEmpty
      && discovery?.pending.isEmpty != false
    {
      if let discovery, discovery.revision != engine.project.eventRevision { continue }
      return
    }
    if startupComplete == nil && .now >= nextActiveCheck
      && streams.contains(where: { $0.source.following }) && !waitingForRestart()
    {
      let active = try containerIndex(
        engine.records(includeOneOff: streams.contains { $0.source.record.scheduled }))
      for index in streams.indices.reversed() where streams[index].source.following {
        let record = streams[index].source.record
        if let current = active[record.id], current.isSameContainer(as: record),
          current.raw["status"]["startedDate"] == record.raw["status"]["startedDate"],
          !current.operationFinished || engine.project.isSupervisedOrRestarting(record.id)
        {
          continue
        }
        try streams.remove(at: index).finish()
        if let current = active[record.id], !current.isSameContainer(as: record) {
          discovery?.pending[record.id] = .native(record)
          discovery?.nextInventoryCheck = .now
        }
      }
      nextActiveCheck = .now + .milliseconds(250)
    }
    _ = timer.wait(timeout: .now() + min(0.04, max(0, until?.timeIntervalSinceNow ?? 0.04)))
  }
}
