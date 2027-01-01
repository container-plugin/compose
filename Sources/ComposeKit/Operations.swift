import Darwin
import Dispatch
import Foundation

extension Options {
  var usesProjectNameForOperations: Bool {
    switch command {
    case "exec", "cp", "attach", "port", "top", "stats", "images", "commit", "export": true
    default: false
    }
  }
}

extension Engine {
  func operate() throws {
    switch options.command {
    case "ps": try listContainers()
    case "ls": try listProjects()
    case "images": try listImages()
    case "volumes": try listVolumes()
    case "port": try showPorts()
    case "logs": try showLogs()
    case "attach":
      guard let service = options.arguments.first else {
        throw ComposeError("usage: compose attach [OPTIONS] SERVICE")
      }
      let target = try cli.withInterruptibleCommands { observer in
        try Engine(project: project, options: options, cli: observer, session: session)
          .operationContainer(service, running: true)
      }
      try attachOutput(to: target)
    case "exec": try execute()
    case "cp": try copyPaths()
    case "stats": try showStats()
    case "top": try showProcesses()
    case "wait": try waitForOperations()
    case "export": try exportFilesystem()
    case "commit": try commitImage()
    default: throw ComposeError("unknown compose operation: \(options.command)")
    }
  }

  func operationRecords(_ services: [String], includeOneOff: Bool = false) throws
    -> [ContainerRecord]
  {
    if !options.usesProjectNameForOperations && !options.usesProjectModelOrInventory,
      !services.isEmpty && !project.files.isEmpty
    {
      _ = try project.order(services, dependencies: .none)
    }
    return try records(services, includeOneOff: includeOneOff)
  }

  func operationIndex() throws -> Int {
    guard let argument = options.value("index") else { return 0 }
    guard let index = Int(argument), index >= 0 else {
      throw ComposeError("--index requires a nonnegative integer")
    }
    return index
  }

  func operationFlag(_ key: String, default defaultValue: Bool = false) -> Bool {
    guard options.has(key) else { return defaultValue && !options.has(key + "=false") }
    switch options.value(key)?.lowercased() {
    case "false", "0", "no", "off": return false
    default: return true
    }
  }

  func operationContainer(_ service: String, running: Bool, includeOneOff: Bool = true)
    throws
    -> ContainerRecord
  {
    let index = try operationIndex()
    let containers = try operationRecords([service], includeOneOff: includeOneOff).filter {
      (!running || $0.running) && $0.matchesOperationIndex(index)
    }
    guard let container = containers.first(where: { !$0.oneOff }) ?? containers.first else {
      let replica = index == 0 ? "" : " (replica \(index))"
      if running { throw ComposeError("service \"\(service)\"\(replica) is not running") }
      throw ComposeError("no container found for service \"\(service)\"\(replica)")
    }
    return container
  }

  private func showPorts() throws {
    let arguments = options.arguments
    guard let service = arguments.first, arguments.count <= 2 else {
      throw ComposeError("usage: compose port [OPTIONS] SERVICE [PRIVATE_PORT]")
    }
    var target: Int?
    if arguments.count == 2 {
      guard let port = UInt16(arguments[1]) else {
        throw ComposeError("invalid private port: \(arguments[1])")
      }
      if port != 0 { target = Int(port) }
    }
    let proto = options.value("protocol")?.lowercased() ?? (arguments.count == 2 ? "tcp" : "")
    let index = try operationIndex()
    let candidates = try inventoryRecords([service], workloadsOnly: true).filter {
      $0.running && $0.matchesOperationIndex(index)
    }
    let regular = candidates.filter { !$0.oneOff }.min {
      let left = $0.labels[Label.number].flatMap(Int.init) ?? 0
      let right = $1.labels[Label.number].flatMap(Int.init) ?? 0
      return (left, $0.id) < (right, $1.id)
    }
    guard let container = regular ?? candidates.first else {
      let replica = index == 0 ? "" : " container #\(index)"
      throw ComposeError("service \"\(service)\" is not running\(replica)")
    }
    let published = container.operationPorts.filter { $0.published != 0 }
    let matching = published.filter {
      (target == nil || $0.target == target) && (proto.isEmpty || $0.proto == proto)
    }
    if let target {
      guard let port = matching.first else {
        let available = published.map { "\($0.target)/\($0.proto)" }.joined(separator: ", ")
        let suffix = available.isEmpty ? "" : ": \(available)"
        throw ComposeError("no port \(target)/\(proto) for container \(container.id)\(suffix)")
      }
      print(port.hostEndpoint)
    } else {
      for port in matching { print("\(port.target)/\(port.proto) -> \(port.hostEndpoint)") }
    }
  }

  private func execute() throws {
    let arguments = options.arguments
    guard let service = arguments.first, arguments.count >= 2 else {
      throw ComposeError("usage: compose exec [OPTIONS] SERVICE COMMAND [ARGS...]")
    }
    if operationFlag("privileged") {
      throw ComposeError("Apple container exec does not support --privileged")
    }
    guard !arguments[1].isEmpty else { throw ComposeError("exec requires a command") }
    let container = try operationContainer(
      service, running: true, includeOneOff: operationIndex() == 0)
    guard !container.providerRelay else {
      throw ComposeError("service \(service) is a provider network relay")
    }
    guard !container.paused else {
      throw ComposeError("container \(container.id) is paused. Run unpause \(service) first")
    }
    var command: [String] = []
    let detached = operationFlag("detach")
    let interactive = !detached && operationFlag("interactive", default: true)
    if detached { command.append("--detach") }
    if interactive { command.append("--interactive") }
    let tty =
      options.has("no-TTY=false") || options.has("no-tty=false") || isatty(STDOUT_FILENO) == 1
    let terminal =
      !operationFlag("no-TTY") && !operationFlag("no-tty") && operationFlag("tty", default: tty)
    if terminal && interactive && isatty(STDIN_FILENO) != 1 {
      throw ComposeError(
        "cannot attach stdin to a TTY-enabled container because stdin is not a terminal")
    }
    if terminal { command.append("--tty") }
    let environment = try ExecEnvironment(options.values("env"), environment: project.environment)
    if let user = options.value("user"), !user.isEmpty { command.append("--user=\(user)") }
    if let directory = options.value("workdir"), !directory.isEmpty {
      guard directory.hasPrefix("/") else {
        throw ComposeError("exec working directory must be an absolute container path", code: 128)
      }
      command += ["--workdir", directory]
    }
    let invocation = environment.invocation(
      for: container, options: command, command: Array(arguments.dropFirst()))
    if cli.dryRun && !detached {
      throw ComposeError("interactive exec is not supported in dry-run mode")
    }
    let status = try cli.status(
      invocation, dryRunSubject: container.id, discardOutput: detached,
      attachedTerminal: detached ? nil : terminal, interactive: interactive)
    if status != 0 { throw ComposeError("", code: status) }
  }

  private func showStats() throws {
    let allProjects = operationFlag("all-projects")
    let aggregate = operationFlag("aggregate")
    let projectView = allProjects || aggregate
    let format = operationFormat(defaultFrom: projectView ? nil : \.statsFormat)
    if projectView && !["", "table", "pretty", "json", "{{json.}}"].contains(format.lowercased()) {
      throw ComposeError("project statistics require --format table or json")
    }
    if allProjects && options.value("project-name")?.isEmpty == false {
      throw ComposeError("--all-projects cannot be combined with --project-name")
    }
    guard options.arguments.isEmpty || !(allProjects || aggregate) else {
      throw ComposeError("--all-projects and --aggregate cannot be combined with service names")
    }
    guard options.arguments.count <= 1 else {
      throw ComposeError("stats takes at most one service")
    }
    let noStream = operationFlag("no-stream")
    let includeStopped = operationFlag("all")
    let terminal = isatty(STDOUT_FILENO) == 1
    let customFormat = !projectView && !["", "table", "json"].contains(format)
    var template: OutputTemplate?
    let poll = DispatchSemaphore(value: 0)
    while true {
      var selected = try inventoryRecords(options.arguments)
        .filter { includeStopped || $0.running }
        .sorted { ($0.project ?? "", $0.id) < ($1.project ?? "", $1.id) }
      if noStream && !projectView && selected.isEmpty { return }
      if customFormat && template == nil { template = try OutputTemplate(format) }
      let snapshots = try sampleStats(
        &selected, projectView: projectView, includeStopped: includeStopped)
      if cli.dryRun { return }
      if noStream && !projectView && selected.isEmpty { return }
      var output = Data()
      try writeOperationStats(
        selected, snapshots: snapshots, format: format, aggregate: aggregate,
        allProjects: allProjects, noTrunc: operationFlag("no-trunc"), template: template,
        write: { output.append($0) })
      if !noStream {
        if !projectView {
          var frame = Data("\u{1B}[H".utf8)
          let lines =
            output.isEmpty
            ? [output]
            : output.split(
              separator: 10, omittingEmptySubsequences: false)
          for line in lines {
            frame.append(line)
            frame.append(contentsOf: "\u{1B}[K\n".utf8)
          }
          frame.append(contentsOf: "\u{1B}[J".utf8)
          output = frame
        } else if terminal {
          output.insert(contentsOf: "\u{1B}[H\u{1B}[J".utf8, at: output.startIndex)
        }
      }
      try FileHandle.standardOutput.write(contentsOf: output)
      if noStream { return }
      _ = poll.wait(timeout: .now() + .seconds(2))
    }
  }

  private func sampleStats(
    _ selected: inout [ContainerRecord], projectView: Bool, includeStopped: Bool
  ) throws -> [Value] {
    func active(_ record: ContainerRecord) -> Bool {
      record.running && (!projectView || !record.paused)
    }
    var targets = selected.filter(active)
    while !targets.isEmpty {
      let arguments = ["stats", "--no-stream", "--format", "json"] + targets.map(\.id)
      if cli.dryRun {
        try cli.run(arguments)
        return []
      }
      let snapshots: [Value]
      let missing: (id: String, error: ComposeError)?
      do {
        guard case .array(let rows) = try cli.json(arguments) else {
          throw ComposeError("expected a JSON array from container stats")
        }
        snapshots = rows
        missing = nil
      } catch let error as ComposeError where error.code == 1 {
        guard
          let target = targets.first(where: { record in
            let headline = "Error: no such container: \(record.id)"
            return error.description == headline
              || error.description
                == "Warning! Running debug build. Performance may be degraded.\n" + headline
          })
        else { throw error }
        snapshots = []
        missing = (target.id, error)
      }

      let observed = try containerIndex(inventoryRecords(options.arguments))
      selected = selected.compactMap { original in
        guard let current = observed[original.id], current.isSameContainer(as: original),
          current.raw["status"]["startedDate"] == original.raw["status"]["startedDate"],
          includeStopped || current.running
        else { return nil }
        return current
      }
      let remaining = Set(selected.filter(active).map(\.id))
      if let missing {
        guard !remaining.contains(missing.id) else { throw missing.error }
        targets.removeAll { !remaining.contains($0.id) }
        continue
      }
      let sampled = Set(targets.map(\.id)).intersection(remaining)
      return snapshots.filter { $0["id"].string.map(sampled.contains) == true }
    }
    return []
  }

  private func showProcesses() throws {
    let containers = try inventoryRecords(options.arguments, workloadsOnly: true)
      .filter(\.running)
      .sorted { $0.id < $1.id }
    let processFields = "pid,ppid,user,args"
    let guest = #"""
      printf '%s\n' "$$"
      if "$@" -A -o pid >/dev/null 2>&1; then
        exec "$@" -A -o \#(processFields)
      fi
      exec "$@" -o \#(processFields)
      """#
    var rows: [[String]] = []
    for container in containers {
      let exec = ["exec", container.id]
      let probe = ["-ec", guest, "compose-top"]
      let command = exec + ["/bin/sh"] + probe + ["ps"]
      if cli.dryRun {
        try cli.run(command)
        continue
      }
      let list: String
      let sampled: Bool
      if let output = try? cli.capture(command) {
        list = output
        sampled = true
      } else {
        do {
          list = try cli.capture(exec + ["ps", "-o", processFields])
          sampled = false
        } catch let error as ComposeError
          where AppleCLI.missingExecutable("ps", in: error.localizedDescription)
        {
          guard let path = cli.busybox(in: container, using: exec, requiring: ["sh", "ps"])
          else { throw error }
          list = try cli.capture(exec + [path, "sh"] + probe + [path, "ps"])
          sampled = true
        }
      }
      let lines = list.split(whereSeparator: \.isNewline)
      let process = sampled ? lines.first : nil
      for line in lines.dropFirst(sampled ? 2 : 1) {
        let fields = line.drop(while: \.isWhitespace).split(
          maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count == 4, fields[0] != process else { continue }
        rows.append([
          container.service ?? container.id, container.labels[Label.number] ?? "",
          String(fields[2]), String(fields[0]), String(fields[1]),
          String(fields[3].drop(while: \.isWhitespace)),
        ])
      }
    }
    if !rows.isEmpty { printOperationTable(["SERVICE", "#", "UID", "PID", "PPID", "CMD"], rows) }
  }

  private func waitForOperations() throws {
    guard !options.arguments.isEmpty else {
      throw ComposeError("usage: compose wait [OPTIONS] SERVICE [SERVICE...]")
    }
    var snapshot = try statusSnapshot(options.arguments, includeOneOff: true)
    let containers = snapshot.records.filter { !$0.providerRelay }
    guard !containers.isEmpty else {
      throw ComposeError("no containers for project \"\(project.name)\"")
    }
    func isActive(_ record: ContainerRecord) -> Bool {
      !record.operationFinished || snapshot.restarting.contains(record.id)
        || project.isObservingRun(record)
    }
    let active = containers.filter(isActive)
    let targets = active.isEmpty ? containers : active
    var pending = try containerIndex(targets)
    let supervisors = pending.compactMapValues { project.supervisorToken($0.id) }
    let scheduledAttempts = pending.compactMapValues {
      ScheduledJobResult.Attempt($0, in: project)
    }
    func matchesTarget(_ record: ContainerRecord, _ target: ContainerRecord) -> Bool {
      guard record.isSameContainer(as: target) else { return false }
      guard let started = target.raw["status"]["startedDate"].string,
        let current = record.raw["status"]["startedDate"].string, current != started
      else { return true }
      guard let token = supervisors[target.id] else { return false }
      return (project.isSupervised(target.id) && project.supervisorToken(target.id) == token)
        || ObservedStart.read(record, in: project)?.supervisor == token
    }
    var independent = try observeIndependentExits(targets, check: cli.checkInterruption)
    var status: Int32 = 0
    var missingStatus = false
    let poll = DispatchSemaphore(value: 0)
    while !pending.isEmpty {
      try cli.checkInterruption()
      let byID = try containerIndex(snapshot.records)
      let saved = try nativeStoppedStatus(
        for: byID.filter { id, record in
          guard let target = pending[id], target.operationFinished else { return false }
          return matchesTarget(record, target) && !isActive(record)
        }, checkCreation: false
      ).codes
      for (id, target) in pending.sorted(by: { $0.key < $1.key }) {
        let observedExit: Int32?
        if let observer = independent[id] {
          if let record = byID[id], record.isSameContainer(as: target),
            record.startIdentity == target.startIdentity, !record.operationFinished,
            try observer.stillRunning(record, check: cli.checkInterruption)
          {
            continue
          }
          if let code = try observer.exitCode(check: cli.checkInterruption) {
            if let record = byID[id] {
              try observer.saveExit(code, for: record, in: project, check: cli.checkInterruption)
            }
            observedExit = code
          } else if let record = byID[id], record.operationFinished,
            record.isSameContainer(as: target), record.startIdentity == target.startIdentity,
            let code = project.exitCode(for: record).flatMap(Int32.init(exactly:)),
            try observer.matchesStopped(record, check: cli.checkInterruption)
          {
            observedExit = code
          } else {
            observedExit = nil
          }
          independent[id] = nil
        } else if let record = byID[id], matchesTarget(record, target) {
          if isActive(record) { continue }
          observedExit = saved[id] ?? project.exitCode(for: record).flatMap(Int32.init(exactly:))
        } else {
          if byID[id] == nil, let token = supervisors[id], project.isSupervised(id),
            project.supervisorToken(id) == token
          {
            continue
          }
          observedExit = project.savedExit(for: target)?.code
        }
        try cli.checkInterruption()
        pending[id] = nil
        let scheduledExit = scheduledAttempts[id].flatMap {
          project.scheduledExit(for: target, attempt: $0)
        }
        if let exit = observedExit ?? scheduledExit {
          print("container \"\(id)\" exited with status code \(exit)")
          status = exit
        } else {
          print("container \"\(id)\" stopped")
          missingStatus = true
        }
      }
      if !pending.isEmpty {
        _ = poll.wait(timeout: .now() + .milliseconds(250))
        snapshot = try statusSnapshot(options.arguments, includeOneOff: true)
      }
    }
    if operationFlag("down-project") {
      try cli.checkInterruption()
      let down = options.nested(
        "down", flags: ["remove-orphans": ["true"], "project-name": [project.name]])
      let engine = Engine(project: project, options: down, cli: cli)
      try engine.session.acquire(project.name, dryRun: cli.dryRun)
      defer { engine.session.release() }
      try engine.lifecycle()
      try engine.refreshHosts()
    }
    if missingStatus { warn("Apple container 1.8 does not report container exit codes") }
    if status != 0 { throw ComposeError("", code: status) }
  }

  private func exportFilesystem() throws {
    guard let service = options.arguments.first else {
      throw ComposeError("usage: compose export [OPTIONS] SERVICE")
    }
    let output = options.value("output").flatMap { $0.isEmpty ? nil : $0 }
    if output == nil && !cli.dryRun && isatty(STDOUT_FILENO) == 1 {
      throw ComposeError("--output is required when exporting to a terminal")
    }
    let container = try operationContainer(service, running: false)
    let flags = output.map { ["--output", $0] } ?? []
    try cli.run(["export"] + flags + [container.id])
  }
}
