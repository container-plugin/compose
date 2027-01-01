import Darwin
import Foundation
import Synchronization

import class ContainerizationOCI.RegistryClient

enum Label {
  static let project = "com.docker.compose.project"
  static let service = "com.docker.compose.service"
  static let number = "com.docker.compose.container-number"
  static let oneOff = "com.docker.compose.oneoff"
  static let runID = "com.docker.compose.run-id"
  static let job = "com.docker.compose.job"
  static let scheduleOwner = "com.docker.compose.schedule-owner"
  static let hash = "com.docker.compose.config-hash"
  static let hook = "com.docker.compose.hook"
  static let hookIndex = "com.docker.compose.hook-index"
  static let dependencies = "com.docker.compose.depends_on"
  static let version = "com.docker.compose.version"
  static let modelEndpoint = "com.docker.compose.model-endpoint"
  static let network = "com.docker.compose.network"
  static let volume = "com.docker.compose.volume"
  static let workingDir = "com.docker.compose.project.working_dir"
  static let configFiles = "com.docker.compose.project.config_files"
  static let image = "com.docker.compose.image"
  static let stopTimeout = "com.docker.compose.stop-timeout"
  static let stopSignal = "com.docker.compose.stop-signal"
  static let generatedHostname = "com.docker.compose.apple.generated-hostname"
  static let exposedPorts = "com.docker.compose.apple.exposed-ports"
}

struct ResourceRecord: Sendable {
  let id: String
  let labels: [String: String]
  let raw: Value
  let binding: BindVolume?

  init(_ raw: Value) throws {
    guard let id = raw["id"].string ?? raw["configuration"]["name"].string,
      !id.isEmpty, !id.hasPrefix("-"), !id.contains("\0")
    else { throw ComposeError("container returned a resource without a valid ID") }
    self.id = id
    binding = nil
    labels = raw["configuration"]["labels"].object.compactMapValues(\.string)
    self.raw = raw
  }

  init(binding: BindVolume) {
    self.binding = binding
    id = binding.name
    labels = binding.labels
    raw = ["configuration": ["driver": "local", "source": .string(binding.source)]]
  }
}

struct ContainerRecord: Sendable {
  private let record: ResourceRecord
  var raw: Value { record.raw }
  var id: String { record.id }
  var labels: [String: String] { record.labels }
  var project: String? { labels[Label.project] }
  var service: String? { labels[Label.service] }
  var index: Int { labels[Label.number].flatMap(Int.init) ?? 1 }
  var oneOff: Bool { labels[Label.oneOff]?.lowercased() == "true" }
  var scheduled: Bool {
    isComposeWorkload && oneOff && service != nil && labels[Label.job] == service
  }
  let state: String
  var running: Bool { state == "running" }
  var image: String { raw["configuration"]["image"]["reference"].string ?? "" }
  var imageDigest: String? { raw["configuration"]["image"]["descriptor"]["digest"].string }
  var imagePlatform: ImagePlatform? {
    let value = raw["configuration"]["platform"]
    guard let os = value["os"].string, let architecture = value["architecture"].string else {
      return nil
    }
    return try? ImagePlatform(
      [os, architecture, value["variant"].string].compactMap { $0 }.joined(separator: "/"))
  }
  var configHash: String? { labels[Label.hash] }
  var isPreStartHook: Bool { labels[Label.hook] == "pre_start" }
  var isComposeWorkload: Bool { configHash != nil && !isPreStartHook }

  func isWorkload(in project: String) -> Bool {
    self.project == project && service?.isEmpty == false && isComposeWorkload
  }

  func isSameContainer(as other: ContainerRecord) -> Bool {
    id == other.id && labels == other.labels && imageDigest == other.imageDigest
      && raw["configuration"]["creationDate"] == other.raw["configuration"]["creationDate"]
  }

  init(_ raw: Value) throws {
    record = try ResourceRecord(raw)
    guard let state = raw["status"]["state"].string, !state.isEmpty else {
      throw ComposeError("container returned no state for \(record.id)")
    }
    self.state = state.lowercased()
  }
}

struct AppleCLI: Sendable {
  private enum Supervision: Sendable {
    case watch(WatchCancellation)
    case interruptible(@Sendable () throws -> Void)
    case control
  }

  let dryRun: Bool
  fileprivate var launchDefaultPlatform: String?
  private var supervision: Supervision?
  var watchCancellation: WatchCancellation? {
    if case .watch(let cancellation) = supervision { return cancellation }
    return nil
  }
  let progressMode: ProgressMode
  private let diagnosticMode: ProgressMode
  private let ansi: String?
  private let terminalProgress: TerminalProgress?

  init(
    dryRun: Bool = false, progress: ProgressMode = .auto, ansi: String? = nil,
    diagnosticMode: ProgressMode? = nil, terminalProgress: TerminalProgress? = nil
  ) {
    self.dryRun = dryRun
    progressMode = progress
    self.diagnosticMode = diagnosticMode ?? progress
    self.ansi = ansi
    self.terminalProgress = terminalProgress
  }

  init(options: Options, tracksTerminalProgress: Bool = false) {
    let quiet = ["run", "build"].contains(options.command) && options.has("quiet")
    self.init(
      dryRun: options.has("dry-run"), progress: quiet ? .quiet : options.progressMode,
      ansi: options.value("ansi"), diagnosticMode: options.progressMode,
      terminalProgress: tracksTerminalProgress ? TerminalProgress.begin(options) : nil)
  }

  func watching(_ cancellation: WatchCancellation?) -> Self {
    var cli = self
    cli.supervision = cancellation.map(Supervision.watch)
    return cli
  }

  func boundedControl() -> Self {
    var cli = self
    cli.supervision = .control
    return cli
  }

  func checkInterruption() throws {
    if case .interruptible(let check) = supervision { try check() }
  }

  func withInterruptibleCommands<T>(_ body: (AppleCLI) throws -> T) throws -> T {
    let received = Mutex<Int32?>(nil)
    let queue = DispatchQueue(label: "compose.command-signals")
    let handlers = [SIGINT, SIGTERM].map { number in
      let handler = DispatchSource.makeSignalSource(signal: number, queue: queue)
      let ready = DispatchSemaphore(value: 0)
      handler.setRegistrationHandler { ready.signal() }
      handler.setEventHandler {
        received.withLock { if $0 == nil { $0 = number } }
      }
      handler.activate()
      ready.wait()
      return (handler, signal(number, { _ in }))
    }
    defer {
      for (handler, _) in handlers { handler.cancel() }
      queue.sync {}
      for (handler, previous) in handlers { signal(Int32(handler.handle), previous) }
    }
    var cli = self
    cli.supervision = .interruptible {
      if let number = received.withLock({ $0 }) { throw ComposeError("", code: 128 + number) }
    }
    let value = try body(cli)
    try cli.checkInterruption()
    return value
  }

  func admitWatchCommand<T>(_ launch: () throws -> T) throws -> T {
    try watchCancellation.map { try $0.admit(launch) } ?? launch()
  }

  func finishProgress() { terminalProgress?.finish() }

  func relinquishProgress() { terminalProgress?.relinquish() }

  func report<T>(
    _ operation: ProgressOperation, _ resource: ProgressResource,
    skippedWhen: (T) -> Bool = { _ in false }, perform: () throws -> T
  ) rethrows -> T {
    try report([(operation, resource)], skippedWhen: skippedWhen, perform: perform)
  }

  func reportPush(
    _ reference: String, ignoreFailures: Bool, perform: () async throws -> Void
  ) async throws {
    let resource = ProgressResource.named(reference)
    event(resource, .working, ProgressOperation.push.labels.working, rendersFrame: true)
    do {
      try await perform()
      event(resource, .done, ProgressOperation.push.labels.done, rendersFrame: true)
    } catch {
      try Task.checkCancellation()
      if error is CancellationError { throw error }
      guard ignoreFailures else {
        event(resource, .error, "Error", rendersFrame: true)
        throw error
      }
      let reason: String
      if case RegistryClient.Error.invalidStatus(let url, let status, _) = error {
        let endpoint = url.prefix { $0 != "?" }
        reason =
          "registry request to \(endpoint) failed with HTTP \(status.code) \(status.reasonPhrase)"
      } else {
        reason = String(describing: error)
      }
      let message = "pushing \(reference) failed: \(reason)"
      if progressMode == .json || progressMode.rendersTTY(ansi: ansi) {
        event(resource, .warning, "Push failed", details: message, rendersFrame: true)
      } else {
        warn(message)
      }
    }
  }

  func report<T>(
    _ operations: [(ProgressOperation, ProgressResource)],
    skippedWhen: (T) -> Bool = { _ in false }, perform: () throws -> T
  ) rethrows -> T {
    for (operation, resource) in operations {
      event(resource, .working, operation.labels.working, rendersFrame: true)
    }
    do {
      let result = try perform()
      let skip = skippedWhen(result)
      for (operation, resource) in operations {
        if skip {
          skipped(resource)
        } else {
          event(resource, .done, operation.labels.done, rendersFrame: true)
        }
      }
      return result
    } catch let error as CancellationError {
      throw error
    } catch let error as DependencyTimeout {
      throw error
    } catch {
      for (_, resource) in operations {
        event(resource, .error, "Error", rendersFrame: true)
      }
      throw error
    }
  }

  func progressNote(_ message: String, _ operation: ProgressOperation, _ resource: ProgressResource)
  {
    progressNote(message, resource: resource, text: operation.labels.working)
  }

  func resourceProgress(
    _ id: String, parent: String? = nil, status: ProgressEvent.Status, text: String
  ) {
    render(
      ProgressEvent(
        id: ProgressResource.named(id).id, parentID: parent.map { ProgressResource.named($0).id },
        status: status, text: text, details: nil, dryRun: nil),
      mode: progressMode, rendersFrame: true)
  }

  func progressNote(
    _ message: @autoclosure () -> String, resource: ProgressResource, text: String,
    details: String? = nil
  ) {
    if progressMode == .json {
      event(resource, .working, text, details: details)
    } else if progressMode != .quiet {
      warn(message())
    }
  }

  func progressWarning(
    _ message: @autoclosure () -> String, resource: ProgressResource, text: String
  ) {
    if diagnosticMode == .json {
      event(resource, .warning, text, mode: diagnosticMode)
    } else {
      warn(message())
    }
  }

  func skipped(_ resource: ProgressResource, reason: String? = nil) {
    render(
      ProgressEvent(
        id: resource.id, parentID: nil, status: .done, text: "Skipped", details: reason, dryRun: nil
      ),
      mode: progressMode, rendersFrame: true)
  }

  func interruptedStart(_ id: String, reason: String) {
    event(.container(id), .error, "not started: \(reason)", rendersFrame: true)
  }

  func trace(_ message: String) {
    if progressMode == .json {
      event(.compose, .working, "Debug", details: message)
    } else if progressMode != .quiet {
      warn(message)
    }
  }

  func information(_ message: String) {
    let value = ProcessInfo.processInfo.environment["COMPOSE_STATUS_STDOUT"]
    let stream =
      value.flatMap(parseComposeBoolean) == true
      ? FileHandle.standardOutput : FileHandle.standardError
    TerminalProgress.write(message + "\n", to: stream)
  }

  func stopping(_ message: String) {
    switch progressMode {
    case .json:
      event(.compose, .working, ProgressOperation.stop.labels.working, details: message)
    case .quiet:
      break
    default:
      if progressMode.rendersTTY(ansi: ansi) {
        information(message)
      } else {
        warn(message)
      }
    }
  }

  private func event(
    _ resource: ProgressResource, _ status: ProgressEvent.Status, _ text: String,
    details: String? = nil, mode: ProgressMode? = nil, rendersFrame: Bool = false
  ) {
    let mode = mode ?? progressMode
    if dryRun && mode != .json { return }
    render(
      ProgressEvent(
        id: resource.id, parentID: nil, status: status, text: text, details: details,
        dryRun: dryRun ? true : nil),
      mode: mode, rendersFrame: rendersFrame)
  }

  private func render(_ event: ProgressEvent, mode: ProgressMode, rendersFrame: Bool) {
    guard mode != .quiet else { return }
    if mode == .json {
      writeProgressJSON(event)
    } else if !rendersFrame || terminalProgress?.emit(event) != true {
      event.writeLine(terminal: mode.rendersTTY(ansi: ansi))
    }
  }

  func process(_ args: [String]) throws -> Process {
    guard !args.isEmpty, !args.contains(where: { $0.contains("\0") }) else {
      throw ComposeError("invalid argument for container")
    }
    let child = Process()
    let operation = Self.operation(args[0])
    if operation == "create" || operation == "run", let launchDefaultPlatform {
      var environment = ProcessInfo.processInfo.environment
      environment["CONTAINER_DEFAULT_PLATFORM"] = launchDefaultPlatform
      child.environment = environment
    } else if args.starts(with: ["image", "push"]) || args.starts(with: ["image", "save"]) {
      // Compose already selected the platforms. An inherited default would narrow a multi-platform index.
      var environment = ProcessInfo.processInfo.environment
      environment.removeValue(forKey: "CONTAINER_DEFAULT_PLATFORM")
      child.environment = environment
    }
    if NativeCommand(rawValue: args[0]) != nil {
      guard let executable = Bundle.main.executableURL else {
        throw ComposeError("cannot locate the Compose executable for the Apple client")
      }
      child.executableURL = executable
      child.arguments = args
    } else {
      child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      child.arguments = ["container"] + args
    }
    return child
  }

  static func missingExecutable(_ name: String, in diagnostic: String) -> Bool {
    diagnostic.split(separator: "\n").first == "Error: failed to find target executable \(name)"
  }

  func busybox(in container: ContainerRecord, using exec: [String], requiring applets: [String])
    -> String?
  {
    var paths = ["/bin/busybox", "/usr/bin/busybox", "/busybox"]
    if let executable = container.raw["configuration"]["initProcess"]["executable"].string,
      executable.hasPrefix("/"), executable.hasSuffix("/busybox"), !paths.contains(executable)
    {
      paths.insert(executable, at: 0)
    }
    return paths.first { path in
      guard let listing = try? capture(exec + [path, "--list"]) else { return false }
      return Set(listing.split(separator: "\n").map(String.init)).isSuperset(of: applets)
    }
  }

  func capture(_ command: LaunchCommand) throws -> String {
    let launch = try command.prepare()
    defer { launch.close() }
    return try capture(launch.arguments, launchSecrets: Array(command.proxies.values))
  }

  func capture(
    _ args: [String], discardOutput: Bool = false, reportEmptyFailure: Bool = true,
    launchSecrets: [String] = []
  ) throws -> String {
    let child = try process(args)
    if supervision != nil {
      let result = try supervisedCommand(child, args: args, discardOutput: discardOutput)
      return try capturedOutput(
        result.output, diagnostics: result.diagnostics, status: result.status, args: args,
        reportEmptyFailure: reportEmptyFailure, launchSecrets: launchSecrets)
    }
    let stdout = Pipe()
    let stderr = Pipe()
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = discardOutput ? FileHandle.nullDevice : stdout
    child.standardError = stderr
    try child.run()
    let diagnostic = Mutex(Data())
    let drain = DispatchGroup()
    drain.enter()
    DispatchQueue.global().async {
      let data = stderr.fileHandleForReading.readDataToEndOfFile()
      diagnostic.withLock { $0 = data }
      drain.leave()
    }
    let data = discardOutput ? Data() : stdout.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    drain.wait()
    return try capturedOutput(
      data, diagnostics: diagnostic.withLock { $0 }, status: terminationCode(child), args: args,
      reportEmptyFailure: reportEmptyFailure, launchSecrets: launchSecrets)
  }

  private func capturedOutput(
    _ data: Data, diagnostics: Data, status: Int32, args: [String], reportEmptyFailure: Bool,
    launchSecrets: [String]
  ) throws -> String {
    guard status == 0 else {
      let detail = redactDiagnostic(
        String(decoding: diagnostics, as: UTF8.self), values: launchSecrets)
      let safeDetail = redactBackendDiagnostic(detail, args: args)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw ComposeError(
        safeDetail.isEmpty && reportEmptyFailure
          ? "container \(Self.operation(args[0])) exited with status \(status)" : safeDetail,
        code: status)
    }
    return String(decoding: data, as: UTF8.self)
  }

  func supervisedCommand(
    _ child: Process, args: [String], discardOutput: Bool = false, input: FileHandle? = nil,
    stdout: FileHandle? = nil, stderr: FileHandle? = nil,
    receive: SupervisedCommand.Receiver? = nil,
    check: () throws -> Void = {}
  ) throws -> SupervisedCommand {
    let timeout: Double? = if case .control = supervision { 5 } else { nil }
    let interruptible: Bool
    if case .interruptible = supervision {
      interruptible = true
    } else {
      interruptible =
        ["build", "cp", "exec", "inspect", "kill", "list", "start"].contains(
          Self.operation(args[0]))
        || (["image", "network", "volume"].contains(args[0])
          && args.dropFirst().first.map { ["inspect", "list", "pull", "push"].contains($0) } == true)
    }
    guard
      let result = try SupervisedCommand.capture(
        child, timeout: timeout, discardOutput: discardOutput, input: input, stdout: stdout,
        stderr: stderr,
        receive: receive, cancellation: watchCancellation, interruptible: interruptible,
        check: {
          try checkInterruption()
          try check()
        }
      )
    else {
      throw ComposeError("container \(args[0]) exceeded its supervision timeout")
    }
    return result
  }

  private func redactBackendDiagnostic(_ message: String, args: [String]) -> String {
    let values = Set(privateArguments(args))
    guard !values.isEmpty else { return message }
    let echoed = Set(args.dropFirst())
    let lines = message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map(String.init).filter { !echoed.contains($0) && !values.contains($0) }
    return redactDiagnostic(lines.joined(separator: "\n"), values: Array(values))
  }

  private func privateArguments(_ args: [String]) -> [String] {
    func assignmentValue(_ argument: Substring) -> String? {
      guard let separator = argument.firstIndex(of: "=") else { return nil }
      return String(argument[argument.index(after: separator)...])
    }

    if args.first == "build" {
      return zip(args, args.dropFirst()).compactMap { flag, value in
        flag == "--build-arg" ? assignmentValue(value[...]) : nil
      }
    }
    let values: [String]
    var publicHostname: String?
    if args.first.map(Self.operation) == "create" {
      let name = args.firstIndex(of: "--name").map { $0 + 1 }
      if let name, args.indices.contains(name), args.contains("\(Label.generatedHostname)=true") {
        publicHostname = "HOSTNAME=" + ServiceHosts.guestHostname(for: args[name])
      }
      values = args.indices.dropFirst().filter { $0 != name }.map { args[$0] }
    } else if args.starts(with: ["network", "create"]) || args.starts(with: ["volume", "create"]) {
      values = Array(args.dropFirst(2).dropLast())
    } else {
      return []
    }
    return values
      + values.enumerated().compactMap { index, value in
        let label = value.hasPrefix("--label=") || (index > 0 && values[index - 1] == "--label")
        if value == publicHostname, index > 0, values[index - 1] == "--env" { return nil }
        let argument =
          ["--env=", "--label=", "--opt="].first(where: { value.hasPrefix($0) })
          .map { value.dropFirst($0.count) } ?? value[...]
        if label && argument.hasPrefix("com.docker.compose.") { return nil }
        return assignmentValue(argument)
      }
  }

  func json(_ args: [String]) throws -> Value {
    let text = try capture(args)
    do { return try Value.parseJSON(text) } catch {
      throw ComposeError(
        "invalid JSON from container \(args.first ?? ""): \(error.localizedDescription)")
    }
  }

  func run(
    _ args: [String], in directory: URL? = nil, dryRunSubject: String = ""
  ) throws {
    let code = try status(args, dryRunSubject: dryRunSubject, in: directory)
    guard code == 0 else { throw ComposeError("", code: code) }
  }

  func run(_ args: [String], _ operation: ProgressOperation, _ resource: ProgressResource) throws {
    try report(operation, resource) { try runProgressCommand(args) }
  }

  func run(
    _ command: LaunchCommand, _ operation: ProgressOperation, _ resource: ProgressResource
  ) throws {
    try report(operation, resource) {
      if dryRun {
        let name = if case .container(let name) = resource { name } else { "" }
        return try run(command.arguments, dryRunSubject: name)
      }
      let launch = try command.prepare()
      defer { launch.close() }
      try runProgressCommand(launch.arguments, launchSecrets: Array(command.proxies.values))
    }
  }

  func reportBuilds(
    _ targets: [(service: String, image: String)], quiet: Bool = false, perform: () throws -> Void
  ) rethrows {
    for target in targets where !quiet {
      event(.image(target.image), .working, "Building", rendersFrame: true)
    }
    do {
      try perform()
    } catch let error as CancellationError {
      throw error
    } catch {
      for target in targets where !quiet || progressMode == .json {
        event(.image(target.image), .error, "Error", rendersFrame: true)
      }
      throw error
    }
    for target in targets where !quiet {
      event(.image(dryRun ? target.service : target.image), .done, "Built", rendersFrame: true)
    }
  }

  func runProgressCommand(_ args: [String], check: () throws -> Void) throws {
    guard !dryRun else { return try run(args) }
    let child = try process(args)
    let result: SupervisedCommand
    if supervision != nil {
      result = try supervisedCommand(child, args: args, discardOutput: true, check: check)
    } else if let supervised = try SupervisedCommand.capture(
      child, discardOutput: true, check: check)
    {
      result = supervised
    } else {
      throw ComposeError("container \(args[0]) exceeded its supervision timeout")
    }
    guard result.status != 0 else { return }
    let detail = redactBackendDiagnostic(
      String(decoding: result.diagnostics, as: UTF8.self), args: args
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    let fallback = "container \(Self.operation(args[0])) exited with status \(result.status)"
    let message = progressMode == .json ? "" : (detail.isEmpty ? fallback : detail)
    throw ComposeError(message, code: result.status)
  }

  func runProgressCommand(
    _ args: [String], quiet: Bool = false, launchSecrets: [String] = []
  ) throws {
    guard !dryRun else { return try run(args) }
    let hideProgress = quiet || progressMode == .quiet
    if progressMode != .json && (hideProgress || args.first != "build") {
      let transfer = args.starts(with: ["image", "pull"]) || args.starts(with: ["image", "push"])
      _ = try capture(
        args, discardOutput: true, reportEmptyFailure: hideProgress || !transfer,
        launchSecrets: launchSecrets)
      return
    }
    let child = try process(args)
    if supervision != nil {
      let result: SupervisedCommand
      if progressMode == .json {
        result = try supervisedCommand(
          child, args: args, stdout: .nullDevice, stderr: .nullDevice)
      } else {
        relinquishProgress()
        var progress = BuildProgress(privateValues: privateArguments(args))
        if progress.values.isEmpty {
          result = try supervisedCommand(
            child, args: args, stdout: .standardError, stderr: .standardError)
        } else {
          result = try supervisedCommand(
            child, args: args, discardOutput: true,
            receive: { bytes, _ in
              progress.receive(bytes)
            })
          progress.finish()
        }
      }
      guard result.status == 0 else { throw ComposeError("", code: result.status) }
      return
    }
    child.standardInput = FileHandle.nullDevice
    if progressMode == .json {
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      try child.run()
    } else {
      relinquishProgress()
      try streamBuildProgress(child, privateValues: privateArguments(args))
    }
    child.waitUntilExit()
    let code = terminationCode(child)
    guard code == 0 else { throw ComposeError("", code: code) }
  }

  private func streamBuildProgress(_ child: Process, privateValues: [String]) throws {
    var progress = BuildProgress(privateValues: privateValues)
    guard !progress.values.isEmpty else {
      child.standardOutput = FileHandle.standardError
      try child.run()
      return
    }
    let pipe = Pipe()
    child.standardOutput = pipe
    child.standardError = pipe
    try child.run()
    let reader = pipe.fileHandleForReading
    while case let chunk = reader.availableData, !chunk.isEmpty {
      progress.receive(chunk)
    }
    progress.finish()
  }

  private struct BuildProgress {
    let values: [String]
    private var pending = Data()

    init(privateValues: [String]) {
      values = privateValues.flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }
    }

    mutating func receive(_ chunk: Data) {
      pending.append(chunk)
      // Native ANSI progress also uses carriage returns to finish frames.
      if let end = pending.lastIndex(where: { $0 == 0x0a || $0 == 0x0d }) {
        write(pending[...end])
        pending.removeSubrange(...end)
      }
    }

    func finish() {
      if !pending.isEmpty { write(pending) }
    }

    private func write(_ data: Data) {
      let frame = String(decoding: data, as: UTF8.self)
      try? FileHandle.standardError.write(
        contentsOf: Data(redactDiagnostic(frame, values: values).utf8))
    }
  }

  func attachedIO(
    _ child: Process, operation: String, terminal: Bool, interactive: Bool
  ) throws -> AttachedIO {
    let suppressCursor = operation == "exec" || !progressMode.rendersTTY(ansi: ansi)
    return try AttachedIO(
      child, terminal: terminal, interactive: interactive,
      pipeDiagnostics: NativeCommand(rawValue: operation) == nil && suppressCursor)
  }

  func status(
    _ args: [String], dryRunSubject: String = "", discardOutput: Bool = false,
    in directory: URL? = nil, attachedTerminal: Bool? = nil, interactive: Bool = false
  ) throws -> Int32 {
    let child = try process(args)
    if let directory { child.currentDirectoryURL = directory }
    if dryRun {
      guard !progressMode.replacesNativeOutput else { return 0 }
      let operation = Self.operation(args[0])
      let command =
        ["volume", "network", "image"].contains(operation)
        ? Array(args.prefix(2)) : [operation]
      let subject: String
      switch operation {
      case "create", "run":
        subject =
          dryRunSubject.isEmpty && args.count >= 3 && args[1] == "--name"
          ? args[2] : dryRunSubject
      case "build" where args.count >= 3 && args[1] == "--tag":
        subject = args[2]
      case "start", "stop", "delete", "kill", "volume", "network", "image", "logs":
        subject = args.last ?? ""
      default:
        subject = dryRunSubject
      }
      let summary = subject.isEmpty ? command : command + [subject]
      warn("[dry-run] container \(summary.joined(separator: " "))")
      return 0
    }
    relinquishProgress()
    if supervision != nil {
      return try supervisedCommand(
        child, args: args, stdout: discardOutput ? .nullDevice : .standardOutput,
        stderr: .standardError
      ).status
    }
    if discardOutput { child.standardOutput = FileHandle.nullDevice }
    if let attachedTerminal {
      let attached = AttachedRun(child)
      defer { attached.close() }
      let io = try attachedIO(
        child, operation: args[0], terminal: attachedTerminal, interactive: interactive)
      defer { io.finish() }
      try attached.launch()
      try io.handoff(to: child)
      try attached.wait {}
    } else {
      try child.run()
      child.waitUntilExit()
    }
    return terminationCode(child)
  }

  private static func operation(_ name: String) -> String {
    NativeCommand(rawValue: name)?.command ?? name
  }

  func terminationCode(_ child: Process) -> Int32 {
    child.terminationReason == .uncaughtSignal
      ? 128 + child.terminationStatus : child.terminationStatus
  }

  func inventory() throws -> [ContainerRecord] {
    guard case .array(let entries) = try json(["list", "--all", "--format", "json"]) else {
      throw ComposeError("expected a JSON array from container list")
    }
    return try entries.map(ContainerRecord.init)
  }

  func resources(_ kind: String, check: (() throws -> Void)? = nil) throws -> [ResourceRecord] {
    let arguments = [kind, "list", "--format", "json"]
    let result = try check.map { try supervisionJSON(arguments, check: $0) } ?? json(arguments)
    guard case .array(let entries) = result else {
      throw ComposeError("expected a JSON array from container \(kind) list")
    }
    return try entries.map(ResourceRecord.init)
  }
}

struct Engine: Sendable {
  let project: Project
  let options: Options
  let cli: AppleCLI
  let session: Session

  init(project: Project, options: Options, cli: AppleCLI, session: Session = Session()) {
    self.project = project
    self.options = options
    var cli = cli
    cli.launchDefaultPlatform = project.appleDefaultPlatform
    self.cli = cli
    self.session = session
  }

  func records(_ services: [String] = [], includeOneOff: Bool = false) throws -> [ContainerRecord] {
    let selected = Set(services)
    return try cli.inventory().filter { item in
      guard item.isWorkload(in: project.name), let name = item.service else { return false }
      return (includeOneOff || !item.oneOff) && (selected.isEmpty || selected.contains(name))
    }.sorted {
      ($0.service ?? "", $0.index, $0.id) < ($1.service ?? "", $1.index, $1.id)
    }
  }
}
