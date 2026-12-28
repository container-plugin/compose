import ContainerPersistence
import Foundation

extension Options {
  var quietBuild: Bool {
    has("quiet-build") || (command == "build" && has("quiet"))
  }
}

struct ImageService {
  let name: String
  let config: Value
  let target: ImageTarget
  private let usesProjectBuildPlatforms: Bool

  var hasBuild: Bool { !config["build"].isNull }
  var hasImage: Bool { config["image"].string?.isEmpty == false }

  init(_ name: String, project: Project, config: Value? = nil) throws {
    guard let config = config ?? project.services[name] else {
      throw ComposeError("no such service: \(name)")
    }
    let reference = project.imageName(name, config: config)
    let platform =
      project.explicitPlatform(for: config, service: name) ?? project.appleDefaultPlatform
    self.name = name
    self.config = config
    usesProjectBuildPlatforms = project.dockerBuildDefaultServices?.contains(name) ?? true
    self.target = try ImageTarget(reference, platform: platform.map { try ImagePlatform($0) })
  }

  func dependentImages(in project: Project) throws -> [ImageDependency] {
    var images: [ImageDependency] = []
    func addMounts(_ container: ImageService) throws {
      for mount in container.config["volumes"].array where mount["type"] == "image" {
        guard let source = mount["source"].string, !source.isEmpty else {
          throw ComposeError("service \(name): image mount requires a source")
        }
        let image = try ImageTarget(source, platform: container.target.platform)
        let selection = try image.selected
        if selection != target { images.append(.init(pull: image, selection: selection)) }
      }
    }
    for step in config["pre_start"].array {
      let hook = try ImageService(name, project: project, config: step)
      if hook.hasImage, hook.target != target {
        images.append(.init(pull: hook.target, selection: hook.target))
      }
      try addMounts(hook)
    }
    try addMounts(self)
    return images
  }

  func buildTargets(
    forLifecycle: Bool = false, requiredPlatforms: [String: Set<ImagePlatform>] = [:]
  ) throws -> ImageBuildTargets {
    let forLifecycle = forLifecycle && usesProjectBuildPlatforms
    let references = [target.reference] + config["build"]["tags"].strings
    var seenPlatforms: Set<ImagePlatform> = []
    var platforms = try config["build"]["platforms"].strings.map { try ImagePlatform($0) }
      .filter { seenPlatforms.insert($0).inserted }
    if let platform = target.platform {
      guard platforms.isEmpty || platforms.contains(platform) else {
        throw ComposeError("service \(name) build.platforms does not include \(platform)")
      }
      if forLifecycle || platforms.isEmpty { platforms = [platform] }
    } else if forLifecycle && platforms.count > 1 {
      let required = references.reduce(into: Set<ImagePlatform>()) {
        $0.formUnion(requiredPlatforms[$1, default: []])
      }
      let shared = platforms.filter(required.contains)
      let fallback = try target.selected.platform
      if !shared.isEmpty, let fallback,
        platforms.contains(fallback) || shared.count > 1
      {
        platforms = shared.contains(fallback) ? shared : shared + [fallback]
      } else {
        platforms = shared
      }
    }
    let selection = platforms.count == 1 ? platforms.first : nil
    let tags = try Self.tags(references, service: name, platform: selection)
    return ImageBuildTargets(platforms: platforms, tags: tags)
  }

  static func tags(_ references: [String], service name: String, platform: ImagePlatform?) throws
    -> [ImageTarget]
  {
    var seen: Set<String> = []
    return try references.compactMap { reference -> ImageTarget? in
      guard seen.insert(reference).inserted else { return nil }
      guard !reference.contains("@") else {
        throw ComposeError(
          "service \(name) cannot build or push tag \(reference). Use a repository name with a tag")
      }
      return try ImageTarget(reference, platform: platform)
    }
  }
}

struct ImageDependency {
  let pull: ImageTarget
  let selection: ImageTarget
}

struct ImageBuildTargets {
  let platforms: [ImagePlatform]
  let tags: [ImageTarget]

  var outputs: [ImageTarget] {
    get throws {
      try tags.flatMap { tag -> [ImageTarget] in
        if platforms.isEmpty { return [tag] }
        return try platforms.map { try ImageTarget(tag.reference, platform: $0) }
      }
    }
  }
}

struct ImageTarget: Hashable, Sendable, CustomStringConvertible {
  let reference: String
  let platform: ImagePlatform?

  init(_ reference: String, platform: ImagePlatform?) throws {
    let pattern =
      #/(?:(?:(?:[a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?)|\[[a-fA-F0-9:]+\])(?::[0-9]+)?/)?[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)*(?::[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127})?(?:@[a-zA-Z][a-zA-Z0-9]*(?:[+._-][a-zA-Z][a-zA-Z0-9]*)*:[a-fA-F0-9]{32,})?/#
    guard reference.wholeMatch(of: pattern) != nil else {
      throw ComposeError("invalid image reference '\(reference)'")
    }
    self.reference = reference
    self.platform = platform
  }

  var description: String {
    if let platform { return "\(reference) for \(platform)" }
    return reference
  }

  var selected: ImageTarget {
    get throws {
      if platform != nil { return self }
      return try ImageTarget(reference, platform: ImagePlatform("linux/arm64"))
    }
  }

  func qualifiedName(keepingTag: Bool) -> String {
    let name = reference.prefix { $0 != "@" }
    let first = name.prefix { $0 != "/" }
    let explicitRegistry =
      first.count < name.count
      && (first.contains(".") || first.contains(":") || first == "localhost"
        || first.contains(where: \.isUppercase))
    let registry = explicitRegistry && first != "index.docker.io" ? String(first) : "docker.io"
    var path = explicitRegistry ? String(name.dropFirst(first.count + 1)) : String(name)
    if registry == "docker.io" && !path.contains("/") { path = "library/" + path }
    if let tag = path.lastIndex(of: ":") {
      if !keepingTag { path.removeSubrange(tag...) }
    } else if keepingTag {
      path += ":latest"
    }
    return "\(registry)/\(path)"
  }

  var storeKey: String { qualifiedName(keepingTag: true) }

  var lookupKey: String { reference.contains("@") ? reference : storeKey }

  var hasLatestTag: Bool {
    guard !reference.contains("@"), let repository = reference.split(separator: "/").last else {
      return false
    }
    guard let colon = repository.lastIndex(of: ":") else { return true }
    return repository[repository.index(after: colon)...] == "latest"
  }
}

struct ImagePlatform: Hashable, Sendable, CustomStringConvertible {
  let os: String
  let arch: String
  let variant: String?

  init(_ value: String) throws {
    let parts = value.lowercased().split(separator: "/", omittingEmptySubsequences: false)
    guard (2...3).contains(parts.count),
      parts.allSatisfy({ $0.wholeMatch(of: #/[a-z0-9][a-z0-9_.-]*/#) != nil })
    else {
      throw ComposeError("invalid image platform '\(value)'. Use os/arch[/variant]")
    }
    os = String(parts[0])
    let rawVariant = parts.count == 3 ? String(parts[2]) : nil
    switch parts[1] {
    case "aarch64", "arm64":
      arch = "arm64"
      variant = rawVariant == "v8" ? nil : rawVariant
    case "x86_64", "x86-64", "amd64":
      arch = "amd64"
      variant = rawVariant == "v1" ? nil : rawVariant
    case "i386", "386":
      arch = "386"
      variant = rawVariant
    case "armhf":
      arch = "arm"
      variant = rawVariant ?? "v7"
    case "armel":
      arch = "arm"
      variant = rawVariant ?? "v6"
    case "arm":
      arch = "arm"
      variant = rawVariant ?? "v7"
    default:
      arch = String(parts[1])
      variant = rawVariant
    }
  }

  var description: String { [os, arch, variant].compactMap { $0 }.joined(separator: "/") }
}

struct ImageBuild: Sendable {
  private enum Dockerfile: Sendable {
    case local(String)
    case withinContext(String)
    case inline(Data)
    case download(URL)
    case stdin

    var needsWorkspace: Bool {
      switch self {
      case .local, .withinContext: false
      case .inline, .download, .stdin: true
      }
    }
  }

  private struct StagedFile: Sendable {
    let name: String
    let data: Data
    let argumentIndex: Int
    let prefix: String
  }

  let service: String
  private let image: String
  let tags: [ImageTarget]
  let outputs: [ImageTarget]
  private let platforms: [ImagePlatform]
  private let source: BuildSource
  private let dockerfile: Dockerfile
  private let gitAccess: GitBuildAccess
  private let arguments: [String]
  private let files: [StagedFile]
  private let quiet: Bool

  var consumesStdin: Bool {
    if case .stdin = dockerfile { return true }
    return source.isStdin
  }

  init(
    _ service: ImageService, project: Project, options: Options, targets: ImageBuildTargets? = nil
  ) throws {
    self.service = service.name
    image = service.target.reference
    let targets = try targets ?? service.buildTargets(forLifecycle: options.command != "build")
    self.tags = targets.tags
    platforms = targets.platforms
    outputs = try targets.outputs
    let build = service.config["build"]
    let source = try BuildSource(
      build["context"].string ?? build.string ?? ".", project: project, service: service.name)
    self.source = source

    let builderSelection = options.command == "build" ? "--builder" : "BUILDX_BUILDER"
    let supported: Set<String> = [
      "args", "cache_to", "context", "dockerfile", "dockerfile_inline", "labels", "no_cache",
      "platforms", "provenance", "pull", "sbom", "secrets", "ssh", "tags", "target",
    ]
    for key in build.object.keys.sorted() where !supported.contains(key) && !key.hasPrefix("x-") {
      let value = build[key]
      let isDefault =
        value.isNull || value == .array([]) || value == .object([:]) || value.bool == false
        || value.string == "" || (key == "network" && value.string == "default")
      guard isDefault else {
        throw ComposeError(
          "service \(service.name) uses build.\(key), which container build does not support. Select a named Buildx builder with \(builderSelection)"
        )
      }
    }

    for kind in ["provenance", "sbom"] {
      let flag = options.command == "build" ? options.value(kind) : nil
      let mode = flag.flatMap { $0.isEmpty ? nil : $0 } ?? build[kind].string ?? ""
      guard mode.isEmpty || parseComposeBoolean(mode) == false || mode == "disabled=true" else {
        throw ComposeError(
          "Apple container build cannot generate \(kind) attestations for service \(service.name). Select a named Buildx builder with \(builderSelection)"
        )
      }
    }

    var arguments: [String] = []
    var files: [StagedFile] = []

    if let inline = build["dockerfile_inline"].string {
      guard build["dockerfile"].isNull else {
        throw ComposeError(
          "service \(service.name) cannot set both build.dockerfile and build.dockerfile_inline")
      }
      dockerfile = .inline(Data(inline.utf8))
    } else {
      let path = build["dockerfile"].string ?? "Dockerfile"
      let purpose = "service \(service.name) build Dockerfile"
      guard !path.contains("\0") else { throw ComposeError("invalid path for \(purpose)") }
      if let url = BuildSource.httpURL(path) {
        dockerfile = .download(url)
      } else if path == "-" {
        dockerfile = .stdin
      } else if path.contains("://") {
        throw ComposeError("\(purpose) requires a file or an HTTP(S) URL")
      } else if case .directory(let directory) = source {
        let file = absolutePath(path, relativeTo: directory)
        try Self.checkFile(file, purpose: purpose)
        dockerfile = .local(file)
      } else if path.hasPrefix("/") {
        try Self.checkFile(path, purpose: purpose)
        dockerfile = .local(path)
      } else {
        try BuildSource.checkRelative(path, purpose: purpose)
        dockerfile = .withinContext(path)
      }
    }

    if case .stdin = dockerfile, source.isStdin {
      throw ComposeError(
        "service \(service.name) cannot read both build context and Dockerfile from stdin")
    }
    let usesStdin = source.isStdin || build["dockerfile"] == "-"
    if usesStdin, options.command != "build" || options.values("file").contains("-") {
      throw ComposeError("build stdin requires a build command and a Compose file from disk")
    }
    let inputs = try Self.inputs(
      for: service.name, build: build, project: project, options: options)
    let exports = try BuildCache.nativeExports(
      build["cache_to"].strings, service: service.name, multiplePlatforms: platforms.count > 1,
      inline: inputs.args["BUILDKIT_INLINE_CACHE"].flatMap(parseComposeBoolean) == true)
    arguments += exports.flatMap { ["--cache-out", $0] }
    var gitAccess = GitBuildAccess()
    gitAccess.keepGit =
      inputs.args["BUILDKIT_CONTEXT_KEEP_GIT_DIR"].flatMap(parseComposeBoolean) ?? false
    let gitSecretIDs: [String]
    if let repository = source.gitRepository, ["https", "http"].contains(repository.scheme ?? "") {
      gitSecretIDs = GitBuildAccess.secretIDs(for: repository)
    } else {
      gitSecretIDs = []
    }
    var gitSecrets: [String: GitBuildAccess.Secret] = [:]
    for (key, value) in inputs.args.sorted(by: { $0.key < $1.key }) {
      arguments += ["--build-arg", "\(key)=\(value)"]
    }
    for (key, value) in inputs.labels.sorted(by: { $0.key < $1.key }) {
      arguments += ["--label", "\(key)=\(value)"]
    }

    var secretIDs: Set<String> = []
    for reference in build["secrets"].array {
      let name = reference["source"].string ?? reference.string ?? ""
      let id = reference["target"].string ?? name
      guard !id.isEmpty, !id.contains(","), !id.contains("="), !id.contains("\0"),
        secretIDs.insert(id).inserted
      else {
        throw ComposeError(
          "service \(service.name) has an invalid or repeated build secret id '\(id)'")
      }
      guard let secret = project.model["secrets"].object[name] else {
        throw ComposeError("service \(service.name) references undefined build secret '\(name)'")
      }
      guard secret["external"].bool != true, secret["external"].object.isEmpty else {
        throw ComposeError(
          "service \(service.name) uses external build secret '\(name)'. Use a file or environment source"
        )
      }
      if let file = secret["file"].string {
        let path = absolutePath(file, relativeTo: project.directory)
        try Self.checkFile(path, purpose: "build secret '\(name)' file")
        if gitSecretIDs.contains(id) {
          gitSecrets[id] = .file(URL(fileURLWithPath: path))
        }
        arguments += ["--secret", "id=\(id),src=\(path)"]
      } else if let variable = secret["environment"].string {
        guard let value = project.resourceValue("secrets", name) else {
          throw ComposeError("build secret '\(name)' requires environment variable \(variable)")
        }
        if gitSecretIDs.contains(id) { gitSecrets[id] = .bytes(Data(value.utf8)) }
        if ProcessInfo.processInfo.environment[variable] == value {
          arguments += ["--secret", "id=\(id),env=\(variable)"]
        } else {
          let filename = "secret-\(files.count)"
          let prefix = "id=\(id),src="
          arguments += ["--secret", prefix + filename]
          files.append(
            .init(
              name: filename, data: Data(value.utf8), argumentIndex: arguments.count - 1,
              prefix: prefix))
        }
      } else {
        throw ComposeError("build secret '\(name)' requires a file or environment source")
      }
    }

    if let id = gitSecretIDs.first(where: { gitSecrets[$0] != nil }), let input = gitSecrets[id] {
      gitAccess.authentication = (id, input)
    }

    if let stage = build["target"].string, !stage.isEmpty { arguments += ["--target", stage] }
    if build["no_cache"].bool == true || options.has("no-cache") { arguments.append("--no-cache") }
    if build["pull"].bool == true || (options.command == "build" && options.has("pull")) {
      arguments.append("--pull")
    }
    quiet = options.quietBuild
    if options.command == "build", let memory = options.value("memory") {
      try Self.validateMemory(memory)
      arguments += ["--memory", memory]
    }
    var ssh = try Self.entries(build["ssh"], field: "build.ssh")
    if let commandSSH = try options.buildSSH() {
      let (id, path) = try Self.entry(commandSSH, field: "--ssh", allowEmptyKey: false)
      ssh[id] = path
    }
    if !ssh.isEmpty {
      guard ssh.count == 1, let value = ssh["default"], value.isNull || value.string == "" else {
        throw ComposeError("service \(service.name) requires container build --ssh default")
      }
      guard let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty
      else {
        throw ComposeError("service \(service.name) build.ssh requires SSH_AUTH_SOCK")
      }
      gitAccess.sshAgent = socket
      arguments += ["--ssh", "default"]
    } else if project.remoteFiles.isEmpty, source.gitRepository?.scheme?.lowercased() == "ssh" {
      guard let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty
      else {
        throw ComposeError("service \(service.name) SSH build context requires SSH_AUTH_SOCK")
      }
      gitAccess.sshAgent = socket
    }
    guard !arguments.contains(where: { $0.contains("\0") }) else {
      throw ComposeError("service \(service.name) contains a NUL in a build argument")
    }
    if let repository = source.gitRepository { try gitAccess.validate(for: repository) }
    self.gitAccess = gitAccess
    self.arguments = arguments
    self.files = files
  }

  func run(_ cli: AppleCLI) throws {
    try cli.reportBuilds([(service, image)], quiet: quiet) { try build(cli) }
  }

  private func build(_ cli: AppleCLI) throws {
    if cli.dryRun {
      try cli.runProgressCommand(["build", "--tag", image], quiet: quiet)
      return
    }
    try cli.watchCancellation?.check()
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appendingPathComponent(
      "compose-build-\(UUID().uuidString)", isDirectory: true)
    let needsWorkspace =
      source.needsWorkspace || dockerfile.needsWorkspace || !files.isEmpty || platforms.count > 1
    if needsWorkspace {
      try manager.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    defer {
      if needsWorkspace { try? manager.removeItem(at: directory) }
    }
    let input = try source.prepare(
      in: directory, gitAccess: gitAccess, cancellation: cli.watchCancellation)
    let context = input.context
    if source.isStdin, input.defaultDockerfile != nil {
      guard case .withinContext("Dockerfile") = dockerfile else {
        throw ComposeError(
          "service \(service) declares a Dockerfile and reads another Dockerfile from stdin")
      }
    }
    let file = directory.appendingPathComponent("Dockerfile")
    let path: String
    switch dockerfile {
    case .local(let local):
      path = local
    case .inline(let data):
      try data.write(to: file)
      path = file.path
    case .download(let url):
      try BuildSource.download(url, to: file, cancellation: cli.watchCancellation)
      path = file.path
    case .stdin:
      try BuildSource.stageStdin(at: file)
      path = file.path
    case .withinContext(let relative):
      let purpose = "service \(service) build Dockerfile"
      let recipe =
        try input.defaultDockerfile ?? BuildSource.child(relative, of: context, purpose: purpose)
      try Self.checkFile(recipe.path, purpose: purpose)
      path = recipe.path
    }

    var arguments = arguments
    // Apple's 1.8 builder can stall with --quiet. Drain plain output instead.
    if quiet || cli.progressMode.replacesNativeOutput {
      arguments += ["--progress", "plain"]
    } else if cli.progressMode != .auto {
      arguments += ["--progress", cli.progressMode.rawValue]
    }
    for file in files {
      let path = directory.appendingPathComponent(file.name)
      guard
        manager.createFile(
          atPath: path.path, contents: file.data, attributes: [.posixPermissions: 0o600])
      else {
        throw ComposeError("could not stage build input for service \(service)")
      }
      arguments[file.argumentIndex] = file.prefix + path.path
    }
    arguments += ["--file", path, context.path]
    do {
      if platforms.count > 1 {
        try buildPlatforms(
          platforms, arguments: arguments, in: directory, cli: cli, quiet: quiet)
      } else {
        var command = ["build"] + tags.flatMap { ["--tag", $0.reference] }
        if let platform = platforms.first { command += ["--platform", platform.description] }
        try cli.runProgressCommand(command + arguments, quiet: quiet)
      }
    } catch let error as ComposeError where error.description.isEmpty && cli.progressMode != .json {
      throw ComposeError("container build failed for service \(service)", code: error.code)
    }
  }

  static func inputs(for service: String, build: Value, project: Project, options: Options) throws
    -> (args: [String: String], labels: [String: String])
  {
    let allowEmptyKey = options.has("print")
    var entries = try Self.entries(
      build["args"], field: "build.args", allowEmptyKey: allowEmptyKey)
    if options.command == "build" {
      for text in options.values("build-arg") {
        let (key, value) = try Self.entry(text, field: "--build-arg", allowEmptyKey: allowEmptyKey)
        entries[key] = value
      }
    }
    var args: [String: String] = [:]
    for (key, value) in entries { args[key] = value.string ?? project.environment[key] }
    var labels = try Self.entries(build["labels"], field: "build.labels").mapValues {
      $0.string ?? ""
    }
    labels[Label.project] = project.name
    labels[Label.service] = service
    labels["com.docker.compose.version"] = Compose.version
    return (args, labels)
  }

  private static func entries(_ input: Value, field: String, allowEmptyKey: Bool = false) throws
    -> Object
  {
    var result: Object = [:]
    switch input {
    case .object(let values):
      for key in values.keys { try checkKey(key, field: field, allowEmptyKey: allowEmptyKey) }
      result = values
    case .array(let list):
      for item in list {
        guard let text = item.string else { throw ComposeError("invalid \(field) entry") }
        let (key, value) = try entry(text, field: field, allowEmptyKey: allowEmptyKey)
        result[key] = value
      }
    case .string(let text):
      let (key, value) = try entry(text, field: field, allowEmptyKey: allowEmptyKey)
      result[key] = value
    case .null: break
    default: throw ComposeError("invalid \(field) entries")
    }
    return result
  }

  private static func entry(_ text: String, field: String, allowEmptyKey: Bool) throws -> (
    String, Value
  ) {
    let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    let key = parts.first.map(String.init) ?? ""
    try checkKey(key, field: field, allowEmptyKey: allowEmptyKey)
    return (key, parts.count == 2 ? .string(String(parts[1])) : .null)
  }

  private static func checkKey(_ key: String, field: String, allowEmptyKey: Bool) throws {
    guard allowEmptyKey || !key.isEmpty, !key.contains("="), !key.contains("\0") else {
      throw ComposeError("invalid key in \(field)")
    }
  }

  static func checkFile(_ path: String, purpose: String) throws {
    let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
      FileManager.default.isReadableFile(atPath: path)
    else {
      throw ComposeError("\(purpose) is not a readable file: \(path)")
    }
  }

  static func validateMemory(_ memory: String) throws {
    guard let size = try? Measurement<UnitInformationStorage>.parse(parsing: memory),
      size.converted(to: .bytes).value < Double(UInt64.max)
    else {
      throw ComposeError("invalid build memory limit '\(memory)'")
    }
  }
}
