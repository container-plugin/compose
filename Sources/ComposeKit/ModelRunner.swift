import Darwin
import Foundation
import Synchronization

struct ModelEndpoint: Codable, Sendable {
  let url: String
  let guestURL: String
  let route: String?

  init(_ value: String, source: String) throws {
    guard !value.contains(where: { $0.isWhitespace || $0.isNewline }),
      !value.utf8.contains(0), var parts = URLComponents(string: value),
      ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.url != nil,
      let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
      parts.fragment == nil, parts.port.map({ (1...65535).contains($0) }) != false
    else { throw ComposeError("\(source) must provide an absolute HTTP or HTTPS model endpoint") }
    url = value
    if ModelRunner.isGuestHost(host) {
      guestURL = value
      route = nil
      return
    }
    let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    guard parts.scheme?.lowercased() == "http", let port = parts.port,
      let endpoint = try? ProviderEndpoint("\(port)=\(address):\(port)"),
      endpoint.local, !endpoint.wildcard
    else {
      throw ComposeError(
        "Set COMPOSE_MODEL_ENDPOINT to a guest-reachable HTTP or HTTPS URL or an HTTP loopback URL with an explicit TCP port"
      )
    }
    parts.host = ModelRelay.hostname
    guard let rewritten = parts.string else { throw ComposeError("invalid model endpoint") }
    guestURL = rewritten
    route = endpoint.message
  }
}

struct ModelRunner {
  private static let runnerVariable = "COMPOSE_MODEL_RUNNER"
  private static let endpointVariable = "COMPOSE_MODEL_ENDPOINT"

  private let executable: URL
  private let environment: [String: String]

  static func resolve(
    _ models: [ModelDeclaration], cli: AppleCLI, prepare: Bool, allowRelay: Bool
  ) throws -> ModelEndpoint? {
    guard !models.isEmpty else { return nil }
    if cli.dryRun {
      if prepare {
        for model in models {
          cli.report(.pull, .named(model.name)) {}
          cli.report(.configure, .named(model.name)) {
            if !cli.progressMode.replacesNativeOutput {
              warn("[dry-run] prepare model \(model.reference)")
            }
          }
        }
      }
      return nil
    }
    let environment = ProcessInfo.processInfo.environment
    let endpoint = try explicitEndpoint(in: environment)
    let configuredPath = environment[runnerVariable]
    let runner =
      try endpoint != nil && configuredPath == nil
      ? nil : ModelRunner(configuredPath: configuredPath, environment: environment)
    let resolved = try runner?.endpoint(override: endpoint) ?? endpoint
    if resolved?.route != nil && !allowRelay {
      throw ComposeError(
        "A Mac loopback model endpoint needs a network. Remove network_mode: none or set COMPOSE_MODEL_ENDPOINT to a guest endpoint"
      )
    }
    if prepare { try runner?.prepare(models, cli: cli) }
    return resolved
  }

  static func explicitEndpoint(in environment: [String: String]) throws -> ModelEndpoint? {
    try environment[endpointVariable].map { try ModelEndpoint($0, source: endpointVariable) }
  }

  private init(configuredPath: String?, environment: [String: String]) throws {
    if let configuredPath {
      guard configuredPath.hasPrefix("/"), !configuredPath.utf8.contains(0),
        let file = Self.executable(at: configuredPath)
      else {
        throw ComposeError("\(Self.runnerVariable) must be an absolute path to an executable file")
      }
      executable = file
    } else {
      let paths = DockerPlugins(environment: environment).directories.map { $0 + "/docker-model" }
      guard let file = paths.lazy.compactMap(Self.executable(at:)).first else {
        throw ComposeError(
          "models require Docker Model Runner. Set \(Self.runnerVariable) to a trusted executable or \(Self.endpointVariable) to a ready endpoint"
        )
      }
      executable = file
    }
    self.environment = DockerPlugins(environment: environment).standaloneEnvironment.merging(
      ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"]
    ) { _, trusted in trusted }
  }

  private static func executable(at path: String) -> URL? {
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let files = FileManager.default
    guard files.isExecutableFile(atPath: url.path),
      let properties = try? files.attributesOfItem(atPath: url.path),
      properties[.type] as? FileAttributeType == .typeRegular,
      let permissions = properties[.posixPermissions] as? Int, permissions & 0o022 == 0
    else { return nil }
    return url
  }

  private func endpoint(override: ModelEndpoint?) throws -> ModelEndpoint {
    struct Status: Decodable {
      let running: Bool?
      let endpoint: String?
      let endpointHost: String?
    }
    let status: Status = try decode(["status", "--json"])
    guard status.running != false else {
      throw ComposeError(
        "Docker Model Runner is stopped. Start it or set \(Self.endpointVariable) to a ready guest endpoint"
      )
    }
    if let override { return override }
    let endpoints = [status.endpoint, status.endpointHost].compactMap { value in
      value.flatMap { try? ModelEndpoint($0, source: "docker-model status") }
    }
    if let endpoint = endpoints.first(where: { $0.route == nil }) ?? endpoints.last {
      return endpoint
    }
    throw ComposeError(
      "docker-model status did not report an endpoint reachable by Apple containers. Set \(Self.endpointVariable) to a guest-reachable HTTP or HTTPS URL"
    )
  }

  private func prepare(_ models: [ModelDeclaration], cli: AppleCLI) throws {
    struct ListedModel: Decodable { let tags: [String]? }
    struct Metadata: Decodable {
      let version: String
      enum CodingKeys: String, CodingKey { case version = "Version" }
    }

    let listed: [ListedModel]? = try? decode(["ls", "--json"])
    let available = Set(
      (listed ?? []).flatMap { $0.tags ?? [] }.compactMap(ModelDeclaration.canonical))
    let needsRuntimeFlags = models.contains { !$0.runtimeFlags.isEmpty }
    let metadata: Metadata? = needsRuntimeFlags ? try? decode(["docker-cli-plugin-metadata"]) : nil
    let supportsFlags = Self.supportsRuntimeFlags(metadata?.version)
    for model in models {
      let resource = ProgressResource.named(model.name)
      if !available.contains(model.canonicalReference) {
        try cli.report(.pull, resource) {
          _ = try invoke(["pull", "--", model.reference])
        }
      }
      var args = ["configure"]
      if let size = model.contextSize { args += ["--context-size", String(size)] }
      // A bare "show" selects the runner's configure subcommand.
      args.append(model.reference == "show" ? model.canonicalReference : model.reference)
      if !model.runtimeFlags.isEmpty {
        if supportsFlags {
          args += ["--"] + model.runtimeFlags
        } else {
          let message =
            "docker-model 1.0.6 or later is needed for runtime_flags on \(model.reference)"
          cli.progressWarning(message, resource: resource, text: message)
        }
      }
      try cli.report(.configure, resource) {
        _ = try invoke(args)
      }
    }
  }

  fileprivate static func isGuestHost(_ value: String) -> Bool {
    let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
    guard host != "localhost", !host.hasSuffix(".localhost"), !host.hasSuffix(".docker.internal")
    else { return false }
    var address = in_addr()
    if inet_aton(host, &address) == 1 {
      let ipv4 = UInt32(bigEndian: address.s_addr)
      return ipv4 != 0 && ipv4 >> 24 != 127
    }
    var ipv6 = in6_addr()
    if inet_pton(AF_INET6, host, &ipv6) == 1 {
      let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
      if bytes.prefix(15).allSatisfy({ $0 == 0 }) { return bytes[15] > 1 }
      if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
        return bytes[12] != 127 && bytes[12...].contains { $0 != 0 }
      }
    }
    return true
  }

  private static func supportsRuntimeFlags(_ value: String?) -> Bool {
    guard
      let match = value?.wholeMatch(
        of:
          #/v?(?<major>[0-9]+)\.(?<minor>[0-9]+)\.(?<patch>[0-9]+)(?<prerelease>-[a-zA-Z0-9.-]+)?(?:\+[a-zA-Z0-9.-]+)?/#
      ),
      let major = Int(match.major), let minor = Int(match.minor), let patch = Int(match.patch)
    else { return false }
    let version = (major, minor, patch)
    return version > (1, 0, 6) || (version == (1, 0, 6) && match.prerelease == nil)
  }

  private func decode<T: Decodable>(_ arguments: [String]) throws -> T {
    let result = try invoke(arguments)
    let decoder = JSONDecoder()
    if let value = try? decoder.decode(T.self, from: result.output) { return value }
    do { return try decoder.decode(T.self, from: result.diagnostics) } catch {
      throw ComposeError("invalid JSON from docker-model \(arguments[0])")
    }
  }

  private func invoke(_ arguments: [String]) throws -> (output: Data, diagnostics: Data) {
    let process = Process()
    process.executableURL = executable
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    process.environment = environment
    process.arguments = arguments
    let output = Pipe()
    let errors = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors
    do { try process.run() } catch {
      throw ComposeError(
        "could not run docker-model \(arguments[0]): \(error.localizedDescription)")
    }
    let diagnostic = Mutex(Data())
    let drain = DispatchGroup()
    DispatchQueue.global().async(group: drain) {
      let data = errors.fileHandleForReading.readDataToEndOfFile()
      diagnostic.withLock { $0 = data }
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    drain.wait()
    let diagnostics = diagnostic.withLock { $0 }
    guard process.terminationStatus == 0 else {
      throw ComposeError(
        "docker-model \(arguments[0]) failed (status \(process.terminationStatus))")
    }
    return (data, diagnostics)
  }
}

extension Engine {
  func modelWorkloads(_ names: [String]) -> [Value] {
    names.flatMap { name in
      let service = project.model["services"][name]
      return [service] + service["pre_start"].array
    }
  }

  func resolvingModels(for workloads: [Value], prepare: Bool = true) throws -> Engine {
    if project.modelRunnerEndpoint != nil { return self }
    let models = try project.modelDeclarations(for: workloads)
    for workload in workloads { _ = try project.modelEnvironment(for: workload) }
    let allowRelay = !workloads.contains {
      $0["provider"].isNull && !$0["models"].object.isEmpty && $0["network_mode"] == "none"
    }
    guard
      let endpoint = try ModelRunner.resolve(
        models, cli: cli, prepare: prepare, allowRelay: allowRelay)
    else { return self }
    var resolved = project
    resolved.modelRunnerEndpoint = endpoint
    return Engine(project: resolved, options: options, cli: cli, session: session)
  }

  func checkModelEndpoints(_ records: [ContainerRecord]) throws -> Engine {
    guard !cli.dryRun else { return self }
    let services = Set(records.compactMap(\.service))
    let engine = try resolvingModels(for: modelWorkloads(services.sorted()), prepare: false)
    let inventoryEndpoint =
      if project.files.isEmpty, records.contains(where: { $0.labels[Label.modelEndpoint] != nil }) {
        try ModelRunner.explicitEndpoint(in: ProcessInfo.processInfo.environment).map {
          digest($0.url)
        }
      } else {
        nil as String?
      }
    for record in records {
      guard let service = record.service else { continue }
      let observed = record.labels[Label.modelEndpoint]
      let expected =
        engine.project.modelEndpointHash(service) ?? (observed == nil ? nil : inventoryEndpoint)
      guard let expected else { continue }
      let matches =
        try observed.map { $0 == expected }
        ?? (record.configHash == engine.project.serviceHash(service))
      guard matches else {
        throw ComposeError("model endpoint changed for \(record.id). Run up to reconcile it")
      }
    }
    return engine
  }
}
