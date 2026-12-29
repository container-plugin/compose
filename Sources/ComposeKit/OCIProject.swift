import ContainerizationOCI
import Foundation

struct OCIProject {
  private static let emptyIncludeEnvironment = ".include-env"
  let options: Options
  let environment: [String: String]
  private var files = [String: String]()
  private(set) var origins = [String: String]()

  init(options: Options, environment: [String: String]) {
    self.options = options
    self.environment = environment
  }

  static func accepts(_ path: String) -> Bool { path.hasPrefix("oci://") }

  mutating func resolve(_ selected: [String]) async throws -> [String] {
    let sources = Set(selected.filter(Self.accepts)).sorted()
    guard !sources.isEmpty else { return selected }
    let references = try sources.map { ($0, try checkedReference($0)) }
    try confirmRemoteProject(sources.joined(separator: ", "), options: options)
    for (path, reference) in references {
      _ = try await load(path, reference: reference)
    }
    return selected.map { files[$0] ?? $0 }
  }

  mutating func load(_ path: String) async throws -> String {
    if let file = files[path] { return file }
    let reference = try checkedReference(path)
    try confirmRemoteProject(path, options: options)
    return try await load(path, reference: reference)
  }

  private func checkedReference(_ path: String) throws -> OCIReference {
    let key = "COMPOSE_EXPERIMENTAL_OCI_REMOTE"
    if let setting = environment[key], !setting.isEmpty {
      guard let enabled = parseComposeBoolean(setting) else {
        throw ComposeError("\(key) environment variable expects a boolean value")
      }
      guard enabled else { throw ComposeError("OCI remote resource is disabled by \(key)") }
    }
    return try Self.reference(path)
  }

  private mutating func load(_ path: String, reference: OCIReference) async throws -> String {
    let registry = try OCIRegistry(
      reference, insecure: options.values("insecure-registry").contains(reference.domain))
    let local = try await Self.extract(
      registry, interpolating: !options.has("no-interpolate"),
      temporary: options.dryRunSourceDirectory)
    files[path] = local.path
    origins[local.path] = path
    return local.path
  }

  func root(containing file: String) -> URL? {
    origins.keys.lazy.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
      .first { file.hasPrefix($0.path + "/") }
  }

  private static func reference(_ path: String) throws -> OCIReference {
    try OCIReference(String(path.dropFirst("oci://".count)))
  }

  private static func extract(_ registry: OCIRegistry, interpolating: Bool, temporary: URL?)
    async throws -> URL
  {
    let root = try await registry.resolve()
    var descriptor = root
    var seen = Set<String>()
    while [MediaTypes.index, MediaTypes.dockerManifestList].contains(descriptor.mediaType) {
      guard seen.insert(descriptor.digest).inserted, seen.count <= 16 else {
        throw ComposeError("Compose OCI index is nested too deeply")
      }
      let index = try await readDocument(ContainerizationOCI.Index.self, descriptor, from: registry)
      guard index.schemaVersion == 2 else { throw ComposeError("invalid OCI image index") }
      var matches = index.manifests.filter { $0.artifactType == ComposeMedia.project }
      if let subject = index.subject,
        subject.artifactType == ComposeMedia.project || index.artifactType == ComposeMedia.project
      {
        matches.append(subject)
      }
      guard matches.count == 1, let match = matches.first else {
        throw ComposeError("an OCI index must identify one Compose project")
      }
      descriptor = match
    }
    guard descriptor.mediaType == MediaTypes.imageManifest else {
      throw ComposeError("expected a Compose OCI image manifest")
    }
    let manifest = try await readDocument(Manifest.self, descriptor, from: registry)
    guard manifest.schemaVersion == 2,
      manifest.artifactType == ComposeMedia.project
        || (manifest.artifactType == nil && manifest.config.mediaType == ComposeMedia.legacyConfig)
    else { throw ComposeError("the OCI reference is not a Compose project") }
    var files = [String: Data]()
    var reserved: Set<String> = ["compose.yaml"]
    var composeFiles: Set<String> = ["compose.yaml"]
    var main = Data()
    try ComposeMedia.validateSizes(manifest.layers)
    for layer in manifest.layers {
      let name: String?
      switch layer.mediaType {
      case ComposeMedia.file where layer.annotations?[ComposeMedia.extends] == nil:
        if !main.isEmpty { main.append(Data("\n---\n".utf8)) }
        main.append(try await registry.fetch(layer))
        continue
      case ComposeMedia.file: name = layer.annotations?[ComposeMedia.fileName]
      case ComposeMedia.environment: name = layer.annotations?[ComposeMedia.environmentName]
      case ComposeMedia.legacyConfig: continue
      default: throw ComposeError("unexpected Compose artifact layer type \(layer.mediaType)")
      }
      guard let name, validFileName(name), reserved.insert(name.lowercased()).inserted else {
        throw ComposeError("invalid or repeated Compose artifact filename")
      }
      if layer.mediaType == ComposeMedia.file { composeFiles.insert(name) }
      files[name] = try await registry.fetch(layer)
    }
    guard !main.isEmpty else { throw ComposeError("the OCI artifact has no Compose files") }
    files["compose.yaml"] = main
    let home = FileManager.default.homeDirectoryForCurrentUser
    let cache =
      ProcessInfo.processInfo.environment["XDG_CACHE_HOME"]
      .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
      ?? home.appendingPathComponent("Library/Caches")
    let cacheDirectory =
      temporary?.appendingPathComponent("oci")
      ?? cache.appendingPathComponent("container-compose/oci")
    let directory =
      cacheDirectory
      .appendingPathComponent(try ParsedDigest(parsing: root.digest).encoded)
    let auxiliaryFiles = Set(files.keys).subtracting(composeFiles)
    var needsEmptyEnvironment = false
    for name in composeFiles {
      guard let data = files[name], let yaml = String(data: data, encoding: .utf8) else {
        throw ComposeError("expected UTF-8 in Compose artifact")
      }
      let documents = try ComposeYAML.parse(yaml)
      let projected = try documents.map {
        try scoped(
          $0, directory: directory, parents: composeFiles,
          environmentFiles: auxiliaryFiles, interpolating: interpolating,
          needsEmptyEnvironment: &needsEmptyEnvironment)
      }
      files[name] = Data(projected.joined(separator: "\n---\n").utf8)
    }
    if needsEmptyEnvironment { files[emptyIncludeEnvironment] = Data() }
    for (name, contents) in files {
      try RuntimeFile(
        location: directory.appendingPathComponent(name), contents: contents, mode: 0o600
      ).install()
    }
    return directory.appendingPathComponent("compose.yaml")
  }

  private static func readDocument<Content: Decodable>(
    _ type: Content.Type, _ descriptor: Descriptor, from registry: OCIRegistry
  ) async throws -> Content {
    let document = try JSONDecoder().decode(
      Document<Content>.self, from: await registry.fetch(descriptor))
    if let mediaType = document.mediaType, mediaType != descriptor.mediaType {
      throw ComposeError("unexpected OCI media type \(mediaType); expected \(descriptor.mediaType)")
    }
    return document.content
  }

  private struct Document<Content: Decodable>: Decodable {
    let mediaType: String?
    let content: Content

    private enum CodingKeys: String, CodingKey { case mediaType }

    init(from decoder: any Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      mediaType =
        fields.contains(.mediaType) ? try fields.decode(String.self, forKey: .mediaType) : nil
      content = try Content(from: decoder)
    }
  }

  private static func scoped(
    _ input: Value, directory: URL, parents: Set<String>, environmentFiles: Set<String>,
    interpolating: Bool, needsEmptyEnvironment: inout Bool
  ) throws -> String {
    func local(_ name: String) -> String {
      let path = directory.appendingPathComponent(name).path
      return interpolating ? path.replacingOccurrences(of: "$", with: "$$") : path
    }

    func validate(_ name: String) throws {
      guard validFileName(name) else {
        throw ComposeError("expected a file inside the Compose artifact")
      }
    }

    let document = try ArtifactFile.rewrite(input) { include in
      guard include.directory == nil || include.directory == "." else {
        throw ComposeError("expected include.project_directory inside the Compose artifact")
      }
      var rewritten = include
      rewritten.paths = try include.paths.map { name in
        if accepts(name) {
          _ = try reference(name)
          return name
        }
        try validate(name)
        guard parents.contains(name) else {
          throw ComposeError("missing include layer in OCI artifact")
        }
        return local(name)
      }
      rewritten.directory = include.directory.map { _ in local(".") }
      let sources = include.environmentSources ?? []
      if sources.isEmpty {
        needsEmptyEnvironment = true
        rewritten.environmentFiles = [local(emptyIncludeEnvironment)]
      } else {
        rewritten.environmentFiles = try sources.map { name in
          try validate(name)
          guard environmentFiles.contains(name) else {
            throw ComposeError("missing include.env_file layer in OCI artifact")
          }
          return local(name)
        }
      }
      return rewritten
    } transform: { reference, _, name in
      if case .parent = reference, accepts(name) {
        _ = try Self.reference(name)
        return name
      }
      try validate(name)
      switch reference {
      case .parent:
        guard parents.contains(name) else {
          throw ComposeError("missing extends layer in OCI artifact")
        }
      case .environment:
        if !environmentFiles.contains(name) { return local(".missing/" + name) }
      case .labels:
        guard environmentFiles.contains(name) else {
          throw ComposeError("missing label_file layer in OCI artifact")
        }
      }
      return local(name)
    }
    return try ComposeYAML.render(document, preservingDirectives: true)
  }

  private static func validFileName(_ name: String) -> Bool {
    name.utf8.count <= 255 && name.lowercased() != "compose.yaml"
      && name.wholeMatch(of: #/[a-zA-Z0-9_][a-zA-Z0-9._-]*/#) != nil
  }
}
