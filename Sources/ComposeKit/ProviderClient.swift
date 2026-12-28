import Darwin
import Foundation

enum ProviderCommand: String {
  case up, down, stop, pull

  fileprivate var operation: ProgressOperation {
    switch self {
    case .up: .create
    case .down: .remove
    case .stop: .stop
    case .pull: .pull
    }
  }
}

struct ProviderService: Sendable {
  let name: String
  let type: String
  let options: [String: [String]]

  init?(_ name: String, config: Value) throws {
    guard !config.isNull else { return nil }
    guard !name.hasPrefix("-"), !name.utf8.contains(0) else {
      throw ComposeError("invalid provider service name")
    }
    guard let type = config["type"].string, type.lowercased() != "compose",
      type.wholeMatch(of: #/(?<identifier>[A-Za-z0-9][A-Za-z0-9_.-]*)/#) != nil
    else {
      throw ComposeError("service \(name) declares an invalid provider type")
    }
    var options: [String: [String]] = [:]
    for (key, values) in config["options"].object {
      guard key.wholeMatch(of: #/(?<option>[A-Za-z0-9][A-Za-z0-9_.-]*)/#) != nil,
        !["help", "project-name"].contains(key)
      else {
        throw ComposeError("service \(name) declares an invalid provider option name")
      }
      guard !values.strings.contains(where: { $0.utf8.contains(0) }) else {
        throw ComposeError("service \(name) declares a provider option containing a NUL")
      }
      options[key] = values.strings
    }
    self.name = name
    self.type = type
    self.options = options
  }
}

struct ProviderResult {
  var prefixed: [String: String] = [:]
  var raw: [String: String] = [:]
  var endpoints: [UInt16: ProviderEndpoint] = [:]
}

private struct ProviderMetadata: Decodable {
  struct Parameter: Decodable {
    let name: String
    let required: Bool?
  }

  struct Command: Decodable {
    let parameters: [Parameter]?
  }

  let description: String?
  let up: Command?
  let down: Command?
  let stop: Command?
  let pull: Command?

  func parameters(for action: ProviderCommand) -> [Parameter]? {
    switch action {
    case .up: up?.parameters
    case .down: down?.parameters
    case .stop: stop?.parameters
    case .pull: pull?.parameters
    }
  }

  var declaresParameters: Bool {
    description?.isEmpty == false || up?.parameters != nil || down?.parameters != nil
  }
}

private struct ProviderMessage: Decodable {
  enum Kind: String, CaseIterable {
    case error, info, debug, setenv, rawsetenv
    case serviceConfig = "get-service-config"
    case relayInfo = "get-relay-info"
    case endpoint = "publish-endpoint"
    case image = "get-image"
  }

  let type: String
  let message: String?
  let platform: String?

  func assignment() throws -> (String, String) {
    let parts = (message ?? "").split(
      separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts.contains(where: { $0.utf8.contains(0) })
    else {
      throw ComposeError("invalid \(type) message")
    }
    return (String(parts[0]), String(parts[1]))
  }
}

private struct ProviderMessageStream {
  private var pending = Data()
  private var depth = 0
  private var quoted = false
  private var escaped = false

  mutating func receive(_ bytes: Data, handle: (ProviderMessage) throws -> Void) throws {
    for byte in bytes {
      if depth == 0 {
        switch byte {
        case 0x09, 0x0a, 0x0d, 0x20: continue
        case 0x7b: break
        default: throw ComposeError("invalid provider JSON message")
        }
      }

      pending.append(byte)
      guard pending.count <= 1024 * 1024 else {
        throw ComposeError("provider JSON message exceeds 1 MiB")
      }
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 0x5c {
          escaped = true
        } else if byte == 0x22 {
          quoted = false
        }
      } else {
        switch byte {
        case 0x22: quoted = true
        case 0x5b, 0x7b: depth += 1
        case 0x5d, 0x7d: depth -= 1
        default: break
        }
      }
      if depth == 0 {
        guard let message = try? JSONDecoder().decode(ProviderMessage.self, from: pending) else {
          throw ComposeError("invalid provider JSON message")
        }
        pending.removeAll(keepingCapacity: true)
        try handle(message)
      }
    }
  }

  func finish() throws {
    guard pending.isEmpty else { throw ComposeError("invalid provider JSON message") }
  }
}

struct ProviderClient {
  let project: Project
  let cli: AppleCLI
  let verbose: Bool
  private let environment = ProcessInfo.processInfo.environment

  func identity(_ service: ProviderService) throws -> String? {
    guard !cli.dryRun else { return nil }
    do {
      return digest(try executable(for: service.type).path)
    } catch {
      throw ComposeError("provider \(service.type) for service \(service.name): \(error)")
    }
  }

  func run(
    _ action: ProviderCommand, service: ProviderService, config: Value, image: ProviderImage? = nil,
    expectedExecutable: String? = nil, beforeLaunch: () throws -> Void = {}
  ) throws -> ProviderResult? {
    if cli.dryRun {
      return cli.report(action.operation, .service(service.name)) {
        if !cli.progressMode.replacesNativeOutput {
          warn("[dry-run] provider \(service.type) \(action.rawValue) \(service.name)")
        }
        return ProviderResult()
      }
    }
    do {
      let executable = try executable(for: service.type)
      if let expectedExecutable, digest(executable.path) != expectedExecutable {
        throw ComposeError("provider executable changed during reconciliation")
      }
      let metadata = metadata(at: executable)
      if action == .stop && metadata?.stop == nil || action == .pull && metadata?.pull == nil {
        return nil
      }
      let filtersOptions = metadata?.declaresParameters == true
      let parameters = filtersOptions ? metadata?.parameters(for: action) ?? [] : []
      for parameter in parameters
      where parameter.required == true && service.options[parameter.name] == nil {
        throw ComposeError("missing required provider option \(parameter.name)")
      }
      let allowed = Set(parameters.map(\.name))
      var arguments = ["compose", "--project-name=\(project.name)", action.rawValue]
      for key in service.options.keys.sorted()
      where !filtersOptions || allowed.contains(key) {
        if action == .pull && ProviderImage.argumentNames.contains(key) {
          throw ComposeError("provider pull option \(key) is reserved")
        }
        arguments += (service.options[key] ?? []).map { "--\(key)=\($0)" }
      }
      if let image { arguments += image.arguments(cli: cli) }
      arguments.append(service.name)

      var wireConfig = config.object
      wireConfig["image"] = .string(project.imageName(service.name))
      wireConfig["build"] = nil
      let payload = Data((try Value.object(wireConfig).json() + "\n").utf8)
      let child = process(executable, arguments: arguments)
      if cli.progressMode.replacesNativeOutput {
        child.standardError = FileHandle.nullDevice
      } else {
        cli.relinquishProgress()
      }
      let privateValues = service.options.values.flatMap { $0 }
      var result = ProviderResult()
      let relay = ProviderRelay(project: project, cli: cli, service: service.name)
      var relayAnswer: Data?
      var createdLink = false
      var completed = false
      defer {
        if createdLink && !completed { try? relay.removeLink() }
      }
      var stream = ProviderMessageStream()
      func finish() throws { try stream.finish() }
      try cli.report(action.operation, .service(service.name)) {
        try execute(child, beforeLaunch: beforeLaunch, finish: finish) { bytes, send in
          try stream.receive(bytes) { message in
            guard let kind = ProviderMessage.Kind(rawValue: message.type) else {
              throw ComposeError("unsupported provider message type \(message.type)")
            }
            switch kind {
            case .info, .debug:
              guard kind == .info || verbose, let message = message.message else { break }
              let redacted = redactDiagnostic(message, values: privateValues)
              guard let line = redacted.split(whereSeparator: \.isNewline).first else { break }
              cli.progressNote(
                "\(service.name): \(line)", resource: .service(service.name),
                text: kind == .info ? "Provider update" : "Provider debug", details: String(line))
            case .error:
              let detail =
                message.message.flatMap { $0.isEmpty ? nil : $0 } ?? "provider reported an error"
              throw ComposeError(redactDiagnostic(detail, values: privateValues))
            case .setenv:
              let (key, value) = try message.assignment()
              result.prefixed[key] = value
            case .rawsetenv:
              let (key, value) = try message.assignment()
              result.raw[key] = value
            case .serviceConfig:
              send { try $0.write(contentsOf: payload) }
            case .relayInfo:
              let answer =
                try relayAnswer
                ?? relay.info(create: action == .up) { createdLink = true }
              relayAnswer = answer
              send { try $0.write(contentsOf: answer) }
            case .endpoint:
              let endpoint = try ProviderEndpoint(message.message ?? "")
              result.endpoints[endpoint.port] = endpoint
              guard result.endpoints.count <= 256 else {
                throw ComposeError("provider published more than 256 relay endpoints")
              }
            case .image:
              guard let image, action == .pull else {
                throw ComposeError("get-image is only supported during provider pull")
              }
              let requested = message.message ?? ""
              let platform = message.platform
              send { try image.send(requested, platform: platform, to: $0, cli: cli) }
            }
          }
        }
      }
      completed = true
      return result
    } catch let error as ComposeError {
      throw ComposeError(
        "provider \(service.type) \(action.rawValue) for service \(service.name): \(error.description)",
        code: error.code)
    } catch {
      throw ComposeError(
        "provider \(service.type) \(action.rawValue) for service \(service.name): \(error.localizedDescription)"
      )
    }
  }

  private func executable(for type: String) throws -> URL {
    let manager = FileManager.default
    func installed(_ path: String) -> URL? {
      guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
      let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      guard manager.isExecutableFile(atPath: file.path),
        (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      else { return nil }
      return file
    }

    if let overrides = environment["COMPOSE_PROVIDER_EXECUTABLES"] {
      guard
        let mapping = try? JSONDecoder().decode([String: String].self, from: Data(overrides.utf8))
      else { throw ComposeError("COMPOSE_PROVIDER_EXECUTABLES must map provider types to paths") }
      if let path = mapping[type] {
        guard let file = installed(path) else {
          throw ComposeError(
            "COMPOSE_PROVIDER_EXECUTABLES must specify an absolute executable file")
        }
        return file
      }
    }

    guard project.remoteFiles.isEmpty else {
      throw ComposeError(
        "remote Compose providers require a host COMPOSE_PROVIDER_EXECUTABLES entry")
    }
    for directory in DockerPlugins(environment: environment).directories {
      if let file = installed(directory + "/docker-" + type) { return file }
    }
    let projectPath = project.directory.resolvingSymlinksInPath().path
    let invocationPath = URL(fileURLWithPath: manager.currentDirectoryPath)
      .resolvingSymlinksInPath().path
    for path in environment["PATH", default: ""].split(separator: ":")
    where DockerPlugins.absolute(String(path)) {
      let candidate = String(path) + "/" + type
      let directory = URL(fileURLWithPath: candidate).deletingLastPathComponent()
        .resolvingSymlinksInPath().path
      guard let file = installed(candidate),
        ![projectPath, invocationPath].contains(where: {
          directory == $0 || directory.hasPrefix($0 + "/") || file.path.hasPrefix($0 + "/")
        })
      else { continue }
      return file
    }
    throw ComposeError(
      "no installed docker-\(type) plugin or host COMPOSE_PROVIDER_EXECUTABLES entry")
  }

  private func process(_ executable: URL, arguments: [String]) -> Process {
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    child.arguments = arguments
    var env = DockerPlugins(environment: environment).standaloneEnvironment
    if let path = env["PATH"] {
      env["PATH"] = path.split(separator: ":").filter { $0.hasPrefix("/") }.joined(separator: ":")
    }
    env["PWD"] = child.currentDirectoryURL?.path
    env["COMPOSE_PROVIDER_MESSAGES"] = ProviderMessage.Kind.allCases.map(\.rawValue)
      .joined(separator: ",")
    child.environment = env
    return child
  }

  private func metadata(at executable: URL) -> ProviderMetadata? {
    let child = process(executable, arguments: ["compose", "metadata"])
    child.standardError = FileHandle.nullDevice
    var data = Data()
    do {
      try execute(child, interactive: false) { bytes, _ in
        data.append(bytes)
        guard data.count <= 1024 * 1024 else {
          throw ComposeError("provider metadata exceeds 1 MiB")
        }
      }
      return try JSONDecoder().decode(ProviderMetadata.self, from: data)
    } catch {
      return nil
    }
  }

  private func execute(
    _ child: Process, interactive: Bool = true, beforeLaunch: () throws -> Void = {},
    finish: () throws -> Void = {},
    receive: (Data, (@Sendable @escaping (FileHandle) throws -> Void) -> Void) throws -> Void
  ) throws {
    let input = Pipe()
    let output = Pipe()
    let writer = input.fileHandleForWriting
    let reader = output.fileHandleForReading
    guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
      throw ComposeError("cannot configure provider input pipe")
    }
    child.standardInput = interactive ? input : FileHandle.nullDevice
    child.standardOutput = output
    try beforeLaunch()
    try child.run()
    let replies = DispatchQueue(label: "compose.provider.replies")
    defer {
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
      replies.sync { try? writer.close() }
      try? reader.close()
    }

    func send(_ answer: @Sendable @escaping (FileHandle) throws -> Void) {
      replies.async {
        do { try answer(writer) } catch { try? writer.close() }
      }
    }

    while true {
      let bytes = reader.availableData
      if bytes.isEmpty { break }
      try receive(bytes, send)
    }
    try finish()
    replies.async { try? writer.close() }
    child.waitUntilExit()
    let code = cli.terminationCode(child)
    guard code == 0 else {
      throw ComposeError("exited with status \(code)", code: code)
    }
  }
}
