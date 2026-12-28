import Darwin
import Foundation
import Synchronization

extension Engine {
  func validateLifecycle() throws {
    if ["up", "create", "run"].contains(options.command), removesOrphans, ignoresOrphans {
      throw ComposeError("cannot combine COMPOSE_IGNORE_ORPHANS and --remove-orphans")
    }
    guard ["create", "up", "start", "restart", "run", "scale"].contains(options.command) else {
      return
    }
    let allowsNoServices =
      options.command == "create"
      || (options.command == "up"
        && (options.has("all-resources") || !project.scheduledJobNames.isEmpty))
    if project.services.isEmpty && !project.files.isEmpty && !allowsNoServices {
      throw ComposeError("no service selected")
    }
    let requested = options.serviceTargets
    let selected = try project.order(requested, dependencies: options.has("no-deps") ? .none : .all)
    for name in selected {
      if ["create", "up", "run", "scale"].contains(options.command) {
        warnIgnoredSwarmSettings(for: name)
      }
      let oneOff = options.command == "run" && name == requested.first
      try validateHooks(for: name, oneOff: oneOff)
      if ["start", "restart"].contains(options.command) {
        try validateInitSteps(for: name, plannedVolumes: [:])
      }
      let service = project.model["services"][name]
      if let health = try Healthcheck(service["healthcheck"]) {
        try health.validate()
      }
    }
  }

  func completionRule(for name: String, selected: [String]) -> Bool? {
    var edges = selected.map { project.model["services"][$0]["depends_on"][name] }
    if options.command == "restart" {
      edges = edges.filter { $0["restart"].bool == true }
    } else if options.registersJobs || options.command == "start" {
      edges += project.scheduledWorkloadNames.map { project.model["jobs"][$0]["depends_on"][name] }
    }
    let rules = edges.filter { $0["condition"] == "service_completed_successfully" }
    guard !rules.isEmpty else { return nil }
    return rules.contains { $0["required"].bool != false }
  }

  func startContainer(
    _ id: String, service: String, selected: [String], restarting: ContainerRecord? = nil,
    check: () throws -> Void = {}
  ) throws {
    try check()
    try session.checkForegroundStartup(observingExits: true)
    if !cli.dryRun && project.isSupervised(id) { return }
    let started = try cli.report(.start, .container(id), skippedWhen: !) {
      try performStart(
        id, service: service, selected: selected, restarting: restarting, check: check)
    }
    if !started, let restarting, try currentContainer(restarting) == nil {
      discardRemovedReplica(restarting)
    }
  }

  private func performStart(
    _ id: String, service: String, selected: [String], restarting: ContainerRecord?,
    check: () throws -> Void
  ) throws -> Bool {
    let supervise = !cli.dryRun && project.needsSupervisor(id)
    let updateWatchExit = session.watchExitUpdate.withLock { $0 }
    var previous: ContainerRecord?
    if !cli.dryRun {
      if let restarting {
        guard let current = try currentContainer(restarting) else { return false }
        previous = current
      } else {
        previous = try records([service]).first { $0.id == id }
      }
      if let previous {
        try updateWatchExit?(.retire(previous))
        try prepareExistingHosts(previous)
      }
      if !supervise { try project.clearExitStatus(id) }
    }
    let completion = completionRule(for: service, selected: selected)
    let deferredCompletion =
      completion != nil
      && selected.contains {
        project.model["services"][$0]["depends_on"][service]["condition"]
          == "service_completed_successfully"
      }
    let observe =
      completion != nil || (options.command == "up" && watchesExitStatus) || updateWatchExit != nil
    func checkStart() throws {
      try session.checkForegroundStartup()
      try check()
    }
    try checkStart()
    if !cli.dryRun && (observe || supervise) {
      let start: AttachedStart
      if supervise {
        if session.liveLogServices.withLock({ $0.contains(service) }),
          try project.serviceLoggingDisabled(id)
        {
          let output = try LiveLog(directory: project.runtimeFiles(id))
          session.liveLogs.withLock { $0[id] = output }
        }
        guard
          let launched = try launchSupervisor(
            id, service: service, restarting: restarting, check: checkStart)
        else { return false }
        start = launched
      } else {
        guard let previous, !previous.running else {
          throw ComposeError("container \(id) changed before attached start")
        }
        start = try startAttached(
          previous, forwardOutput: options.command == "up" && !options.has("wait"),
          check: checkStart)
        if start.instance == nil, ["start", "restart"].contains(options.command) {
          if let restarting, try currentContainer(restarting) == nil { return false }
          let code = cli.terminationCode(start.process)
          if code != 0 { throw ComposeError("could not start container \(id)", code: code) }
        }
      }
      if observe
        && (completion == nil || watchesExitStatus || deferredCompletion || updateWatchExit != nil)
      {
        session.attached.withLock { $0[id] = start }
        if let instance = start.instance { try updateWatchExit?(.enroll(instance)) }
      }
      try cli.watchCancellation?.check()
      if let instance = start.instance, instance.running && start.process.isRunning {
        try refreshHosts()
        try runHooks(.postStart, service: service, container: instance, check: checkStart)
      }
      if let required = completion, !deferredCompletion {
        if cli.watchCancellation == nil && session.foregroundStartup.withLock({ $0 == nil }) {
          start.process.waitUntilExit()
        } else {
          let poll = DispatchSemaphore(value: 0)
          while start.process.isRunning {
            try cli.watchCancellation?.check()
            try session.checkForegroundStartup(observingExits: true)
            _ = poll.wait(timeout: .now() + .milliseconds(100))
          }
        }
        let code = attachedExit(start)
        session.jobs.withLock { $0[id] = code }
        refreshHosts(afterChangeTo: id)
        try session.checkForegroundStartup(observingExits: true)
        if code != 0 && required {
          throw ComposeError("service \(service) exited with status \(code)", code: code)
        }
      }
    } else {
      let started = try runReplicaCommand(allowingMissing: restarting, check: checkStart) {
        try cli.runProgressCommand(["start", id], check: checkStart)
      }
      guard started else { return false }
      try refreshHosts()
      if let previous {
        try runHooks(.postStart, service: service, container: previous, check: checkStart)
      }
    }
    return true
  }

  func startAttached(
    _ previous: ContainerRecord, output: ServiceOutput? = nil, interactive: Bool = false,
    forwardOutput: Bool = true, check: () throws -> Void
  ) throws -> AttachedStart {
    try check()
    if output != nil || forwardOutput { cli.relinquishProgress() }
    let flags = interactive ? ["--interactive"] : []
    let child = try cli.process(["start", "--attach"] + flags + [previous.id])
    if let output {
      try cli.admitWatchCommand { try output.run(child) }
    } else {
      child.standardInput = FileHandle.nullDevice
      if !forwardOutput {
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
      }
      try cli.admitWatchCommand { try child.run() }
    }
    let identity = AttachedProcessIdentity(child)
    var handedOff = false
    defer {
      if !handedOff { identity?.stop() }
    }
    func checkObservation() throws {
      try cli.watchCancellation?.check()
      try check()
    }
    let poll = DispatchSemaphore(value: 0)
    func observeStart() throws -> ContainerRecord? {
      let inventory = try cli.supervisionInventory(check: checkObservation)
      guard let current = inventory.first(where: { $0.id == previous.id }) else { return nil }
      guard current.isSameContainer(as: previous) else {
        throw ComposeError(
          "container \(previous.id) changed during reconciliation; retry \(options.command)")
      }
      guard
        current.running
          || (current.startIdentity != nil && current.startIdentity != previous.startIdentity)
      else { return nil }
      return current
    }
    do {
      while child.isRunning {
        do {
          if let instance = try observeStart(), instance.running || !child.isRunning {
            handedOff = true
            return AttachedStart(process: child, instance: instance, owner: .client(identity))
          }
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          if child.isRunning { throw error }
          break
        }
        if !child.isRunning { break }
        _ = poll.wait(timeout: .now() + .milliseconds(100))
      }
      let instance = try? observeStart()
      try checkObservation()
      handedOff = true
      return AttachedStart(process: child, instance: instance, owner: .client(identity))
    } catch is CancellationError where cli.watchCancellation != nil {
      identity?.stop()
      guard let instance = recoverCancelledWatchStart(previous) else { throw CancellationError() }
      handedOff = true
      return AttachedStart(process: child, instance: instance, owner: .client(identity))
    }
  }

  func recoverCancelledWatchStart(_ previous: ContainerRecord) -> ContainerRecord? {
    let deadline = ProcessInfo.processInfo.systemUptime + 1
    let poll = DispatchSemaphore(value: 0)
    while true {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0,
        let inventory = try? cli.supervisionInventory(timeout: remaining, check: {}),
        let current = inventory.first(where: { $0.id == previous.id }),
        current.isSameContainer(as: previous)
      else { return nil }
      if let identity = current.startIdentity, identity != previous.startIdentity {
        return current
      }
      let pause = min(deadline - ProcessInfo.processInfo.systemUptime, 0.04)
      if pause > 0 { _ = poll.wait(timeout: .now() + pause) }
    }
  }

  func waitUntilReady(
    _ services: [String], timeout: Int, condition: ReadinessCondition? = nil,
    check: () throws -> Void = {}
  ) throws {
    guard !services.isEmpty else { return }
    let deadline = timeout > 0 ? ProcessInfo.processInfo.systemUptime + Double(timeout) : .infinity
    func remaining() -> Double { deadline - ProcessInfo.processInfo.systemUptime }
    func checkWait() throws {
      try session.checkForegroundStartup()
      try check()
      guard remaining() > 0 else {
        if condition != nil { throw DependencyTimeout() }
        throw ComposeError("application not healthy after \(timeout)s")
      }
    }
    func readInventory() throws -> [ContainerRecord] {
      let inventory: [ContainerRecord]
      do {
        inventory = try cli.supervisionInventory(check: checkWait)
      } catch {
        try checkWait()
        throw error
      }
      try checkWait()
      try session.checkForegroundStartup(observingExits: true, inventory: inventory)
      try checkWait()
      return inventory
    }

    let inventory = try readInventory()
    let entries = Dictionary(
      grouping: inventory.filter {
        $0.isWorkload(in: project.name) && !$0.oneOff
      },
      by: { $0.service ?? "" })
    var targets: [(record: ContainerRecord, condition: ReadinessCondition)] = []
    for name in services {
      let config = project.model["services"][name]
      let scale = options.values("scale").last { $0.hasPrefix(name + "=") }
      let replicas =
        scale.flatMap { Int($0.dropFirst(name.count + 1)) } ?? config["scale"].int ?? config[
          "deploy"]["replicas"].int ?? 1
      if replicas == 0 { continue }
      let items = entries[name, default: []].sorted { ($0.index, $0.id) < ($1.index, $1.id) }
      guard !items.isEmpty else {
        switch condition {
        case .completed: throw ComposeError("missing dependency \(name)")
        case nil: throw ComposeError("\(project.name) is missing dependency \(name)")
        default: throw ComposeError("service \(name) has no containers")
        }
      }
      let completes =
        condition == .completed
        || (condition == nil && completionRule(for: name, selected: services) != nil)
      for item in items {
        if completes {
          targets.append((item, .completed))
        } else if project.hasHealthcheck(item) {
          targets.append((item, .healthy))
        } else if condition == .healthy {
          throw ComposeError("container \(item.id) has no healthcheck configured")
        } else {
          targets.append((item, .running))
        }
      }
    }
    try waitForReplicas(
      targets, inventory: inventory, readInventory: readInventory, remaining: remaining,
      check: checkWait)
  }

  private func waitForReplicas(
    _ targets: [(record: ContainerRecord, condition: ReadinessCondition)],
    inventory: [ContainerRecord], readInventory: () throws -> [ContainerRecord],
    remaining: () -> Double, check: () throws -> Void
  ) throws {
    guard !targets.isEmpty else { return }
    let completions = targets.compactMap { target in
      target.condition == .completed && target.record.running ? target.record : nil
    }
    let independent =
      completions.isEmpty ? [:] : try observeIndependentExits(completions, check: check)
    let poll = DispatchSemaphore(value: 0)
    var inventory = inventory
    var refreshed = Set<String>()
    try cli.report(targets.map { ($0.condition.progress, .container($0.record.id)) }) {
      while true {
        try check()
        let current = try containerIndex(inventory)
        var pending = false
        for (initial, condition) in targets {
          guard let item = current[initial.id] else {
            throw ComposeError("container \(initial.id) disappeared")
          }
          guard item.isSameContainer(as: initial) else {
            throw ComposeError("container \(initial.id) changed while waiting")
          }
          if condition == .completed {
            guard
              let code = try completion(
                of: item, initial: initial, independent: independent[item.id], check: check)
            else {
              pending = true
              continue
            }
            if let child = session.attached.withLock({ $0[item.id] }), !child.supervised,
              refreshed.insert(item.id).inserted
            {
              do {
                try refreshHosts(inventory: inventory, check: check)
              } catch {
                try check()
                warn("could not refresh host entries for \(item.id): \(error)")
              }
            }
            if code != 0 {
              throw ComposeError(
                "service \"\(item.service ?? item.id)\" didn't complete successfully: exit \(code)")
            }
          } else if try !isReady(item, healthy: condition == .healthy) {
            pending = true
          }
        }
        try check()
        if !pending { return }
        _ = poll.wait(timeout: .now() + min(0.2, max(0, remaining())))
        inventory = try readInventory()
      }
    }
  }
}

struct Healthcheck: Codable, Sendable {
  let command: [String]
  let retries: Int
  let timeout: Double
  let interval: Double
  let startInterval: Double
  let startPeriod: Double

  static func disabled(_ config: Value) -> Bool {
    config["disable"].bool == true || config["test"].strings.first == "NONE"
  }

  static func imageSettings(_ config: Value, inheriting original: Value) throws -> Value {
    if !config["start_interval"].isNull && config["start_period"].isNull {
      throw ComposeError("healthcheck.start_interval requires healthcheck.start_period to be set")
    }
    var check = original.object
    if disabled(config) {
      check["Test"] = ["NONE"]
    } else if !config["test"].array.isEmpty {
      check["Test"] = config["test"]
    }
    if let retries = config["retries"].int, retries != 0 { check["Retries"] = .int(retries) }
    for (key, field) in [
      ("interval", "Interval"), ("timeout", "Timeout"), ("start_period", "StartPeriod"),
      ("start_interval", "StartInterval"),
    ] {
      guard let duration = config[key].string else { continue }
      guard let nanos = GoDuration.nanoseconds(duration), nanos == 0 || nanos >= 1_000_000 else {
        throw ComposeError("healthcheck.\(key) must be zero or at least 1ms")
      }
      if nanos > 0 { check[field] = .int(Int(nanos)) }
    }
    return check.isEmpty ? .null : .object(check)
  }

  init?(_ config: Value, image: Value = .null) throws {
    let check = try Self.imageSettings(config, inheriting: image["Healthcheck"])
    let test = check["Test"].strings
    guard let kind = test.first, kind != "NONE" else { return nil }
    if kind == "CMD-SHELL" {
      guard test.count == 2 else {
        throw ComposeError("CMD-SHELL healthcheck requires a command string")
      }
      let shell = image["Shell"].strings
      command = (shell.isEmpty ? ["/bin/sh", "-c"] : shell) + [test[1]]
    } else if kind == "CMD" {
      command = Array(test.dropFirst())
    } else {
      throw ComposeError("unknown healthcheck test type")
    }
    let attempts = check["Retries"].int ?? 0
    retries = attempts != 0 ? attempts : 3
    func duration(_ field: String, fallback: Double) -> Double {
      let nanoseconds = check[field].int ?? 0
      return nanoseconds != 0 ? Double(nanoseconds) / 1e9 : fallback
    }
    timeout = duration("Timeout", fallback: 30)
    interval = duration("Interval", fallback: 30)
    startInterval = duration("StartInterval", fallback: 5)
    startPeriod = duration("StartPeriod", fallback: 0)
  }

  func validate() throws {
    guard !command.isEmpty, command.first?.isEmpty == false,
      !command.contains(where: { $0.utf8.contains(0) }), retries > 0,
      interval > 0, timeout > 0, startInterval > 0, startPeriod >= 0
    else {
      throw ComposeError("invalid healthcheck command, retries or duration")
    }
  }

  enum ProbeResult: Equatable {
    case passed
    case failed(String)
  }

  func probe(
    _ record: ContainerRecord, cli: AppleCLI, check: () throws -> Void = {}
  ) throws -> ProbeResult {
    let limit = 2048
    guard
      let result = try SupervisedCommand.capture(
        cli.process(["exec", record.id] + command), outputLimit: limit, timeout: timeout,
        check: check)
    else {
      return .failed("health check exceeded timeout (\(timeout)s)")
    }
    let status = result.status
    guard status != 0 else { return .passed }
    let environment = record.raw["configuration"]["initProcess"]["environment"].strings
    let privateValues = environment.compactMap { entry -> String? in
      guard let separator = entry.firstIndex(of: "=") else { return nil }
      let value = String(entry[entry.index(after: separator)...])
      return mayContainCredential(name: String(entry[..<separator]), value: value) ? value : nil
    }
    let outputText = String(decoding: result.output, as: UTF8.self)
    let lines = redactDiagnostic(outputText, values: privateValues)
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let text = lines.suffix(10).joined(separator: "\n")
    let printable = text.unicodeScalars.filter {
      $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
    }
    let bytes = String(printable).utf8.suffix(limit).drop { $0 & 0xc0 == 0x80 }
    let detail = String(decoding: bytes, as: UTF8.self)
    let message = "health check exited with status \(status)"
    return .failed(detail.isEmpty ? message : "\(message): \(detail)")
  }
}

func durationSeconds(_ value: Value, fallback: Double) throws -> Double {
  guard let text = value.string else { return fallback }
  if text == "0" { return 0 }
  let scale: [String: Double] = [
    "d": 24 * 3600, "w": 7 * 24 * 3600,
    "h": 3600, "m": 60, "s": 1, "ms": 0.001, "us": 1e-6, "\u{00b5}s": 1e-6, "ns": 1e-9,
  ]
  var rest = text[...]
  var total = 0.0
  while !rest.isEmpty {
    guard
      let part = rest.prefixMatch(
        of: #/(?<amount>[0-9]+(?:\.[0-9]+)?)(?<unit>ns|us|\u{00b5}s|ms|s|m|h|d|w)/#),
      let amount = Double(part.output.amount), let unit = scale[String(part.output.unit)]
    else { throw ComposeError("invalid duration '\(text)'") }
    total += amount * unit
    rest = rest[part.range.upperBound...]
  }
  guard !text.isEmpty, total.isFinite else { throw ComposeError("invalid duration '\(text)'") }
  return total
}
