import Foundation

enum BuildBackend {
  case apple
  case buildx(String)

  init(options: Options) throws {
    let flag = options.command == "build" ? options.value("builder") : nil
    let builder =
      flag.flatMap { $0.isEmpty ? nil : $0 }
      ?? ProcessInfo.processInfo.environment["BUILDX_BUILDER"]
    guard let name = builder, !name.isEmpty, name != "default" else {
      self = .apple
      return
    }
    guard name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil else {
      throw ComposeError("invalid Buildx builder name")
    }
    self = .buildx(name)
  }
}

struct BuildxBuild {
  private struct Secret {
    enum Input {
      case file(String)
      case data(Data)
    }

    let id: String
    let input: Input
  }

  private struct Target {
    let id: String
    let service: String
    let primaryTag: ImageTarget
    let additionalTags: [ImageTarget]
    let settings: Value
    let secrets: [Secret]

    var consumesStdin: Bool { settings["context"] == "-" || settings["dockerfile"] == "-" }
  }

  private let builder: String
  private let projectDirectory: URL
  private let contextTargets: [Target]
  private let targets: [Target]
  private let check: Bool
  private let quiet: Bool
  private let progressMode: ProgressMode
  private let parallelLimit: Int
  let pushTags: [ImagePushTags]

  init(
    _ builder: String, services: [String], engine: Engine,
    lifecycleTargets: [String: ImageBuildTargets] = [:]
  ) throws {
    let project = engine.project
    let options = engine.options
    self.builder = builder
    projectDirectory = project.directory
    check = options.has("check")
    quiet = options.quietBuild
    progressMode = options.progressMode
    parallelLimit = options.parallelLimit
    guard !options.has("memory") else {
      throw ComposeError(
        "--memory configures the Apple builder. Configure memory on the selected Buildx builder")
    }
    guard let plan = try engine.bakePlan(for: services, execution: true) else {
      contextTargets = []
      targets = []
      pushTags = []
      return
    }

    let group = Set(plan.definition["group"]["default"]["targets"].strings)
    var contextTargets: [Target] = []
    var targets: [Target] = []
    var pushTags: [ImagePushTags] = []
    for id in plan.definition["target"].object.keys.sorted() {
      guard let name = plan.servicesByTarget[id] else { continue }
      let service = try ImageService(name, project: project, config: project.disabledServices[name])
      let build = service.config["build"]
      var fields = plan.definition["target"][id].object
      let image =
        try lifecycleTargets[name] ?? service.buildTargets(forLifecycle: options.command != "build")
      fields["platforms"] =
        image.platforms.isEmpty ? nil : .array(image.platforms.map { .string($0.description) })
      fields["tags"] = .array(image.tags.map { .string($0.reference) })
      let settings = Value.object(fields)
      if !build["dockerfile"].isNull && !build["dockerfile_inline"].isNull {
        throw ComposeError(
          "service \(name) cannot set both build.dockerfile and build.dockerfile_inline")
      }
      if let isolation = build["isolation"].string, isolation != "default" {
        throw ComposeError(
          "service \(name) uses build.isolation, which Buildx Bake does not support")
      }
      if settings["context"] == "-", settings["dockerfile"] == "-" {
        throw ComposeError(
          "service \(name) cannot read both build context and Dockerfile from stdin")
      }
      for entitlement in settings["entitlements"].strings {
        guard
          entitlement == "network.host" || entitlement == "security.insecure"
            || entitlement == "device" || entitlement.hasPrefix("device=")
        else { throw ComposeError("unsupported Buildx entitlement: \(entitlement)") }
      }
      let secrets = try Self.secrets(for: build, project: project)
      let primaryTag = image.tags.first ?? service.target
      var references = Set([primaryTag.storeKey])
      let additionalTags = image.tags.filter { references.insert($0.storeKey).inserted }
      let target = Target(
        id: id, service: name, primaryTag: primaryTag,
        additionalTags: additionalTags,
        settings: settings, secrets: secrets)
      if group.contains(id) {
        targets.append(target)
        if service.hasImage {
          pushTags.append(
            (name, [target.primaryTag.reference] + target.additionalTags.map(\.reference)))
        }
      } else {
        contextTargets.append(target)
      }
    }
    let stdinCount = (targets + contextTargets).filter(\.consumesStdin).count
    guard stdinCount <= 1 else { throw ComposeError("build stdin can only be used by one service") }
    if stdinCount == 1 {
      guard options.command == "build" else {
        throw ComposeError("build stdin requires a build command and a Compose file from disk")
      }
      if options.values("file").contains("-") {
        throw ComposeError("build stdin requires a Compose file from disk")
      }
    }
    self.contextTargets = contextTargets
    self.targets = targets
    self.pushTags = pushTags
  }

  func run(_ cli: AppleCLI) throws {
    guard !targets.isEmpty else { return }
    try cli.reportBuilds(targets.map { ($0.service, $0.primaryTag.reference) }, quiet: quiet) {
      try bake(cli)
    }
  }

  private func bake(_ cli: AppleCLI) throws {
    let mode = quiet ? ProgressMode.quiet : progressMode
    if cli.dryRun {
      for target in targets where !mode.replacesNativeOutput {
        warn(
          "[dry-run] docker buildx bake --builder \(builder) \(check ? "check" : "build") \(target.service)"
        )
      }
      return
    }

    try cli.watchCancellation?.check()
    let manager = FileManager.default
    let workspace = manager.temporaryDirectory.appendingPathComponent(
      "compose-buildx-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(
      at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: workspace) }
    let file = workspace.appendingPathComponent("compose-bake.json")
    var archives: [(file: URL, target: Target)] = []
    var targetDefinitions: Object = [:]
    var permissions: Set<String> = ["fs.read=" + workspace.path, "fs.write=" + workspace.path]
    let outputIDs = Set(targets.map(\.id))
    for (index, target) in (targets + contextTargets).enumerated() {
      var settings = target.settings
      if settings["context"] == "-" {
        let input = try BuildSource.stdin.prepare(in: workspace)
        if let recipe = input.defaultDockerfile {
          guard settings["dockerfile"] == "Dockerfile" || settings["dockerfile"].isNull,
            settings["dockerfile-inline"].isNull
          else {
            throw ComposeError(
              "service \(target.service) declares a Dockerfile and reads another Dockerfile from stdin"
            )
          }
          settings["dockerfile"] = .string(recipe.path)
        } else if let path = settings["dockerfile"].string, !path.hasPrefix("/"),
          !path.contains("://")
        {
          let recipe = try BuildSource.child(path, of: input.context, purpose: "build Dockerfile")
          settings["dockerfile"] = .string(recipe.path)
        }
        settings["context"] = .string(input.context.path)
      } else if settings["dockerfile"] == "-" {
        let recipe = workspace.appendingPathComponent("Dockerfile")
        try BuildSource.stageStdin(at: recipe)
        settings["dockerfile"] = .string(recipe.path)
      }
      if let path = settings["dockerfile"].string, let url = BuildSource.httpURL(path) {
        let stagedDockerfile = workspace.appendingPathComponent("Dockerfile-\(index)")
        try BuildSource.download(url, to: stagedDockerfile, cancellation: cli.watchCancellation)
        settings["dockerfile"] = .string(stagedDockerfile.path)
      }
      if !outputIDs.contains(target.id) {
        settings["output"] = [["type": "cacheonly"]]
      } else if !check {
        let archive = workspace.appendingPathComponent("image-\(index).tar")
        // Apple Container can fail to import duplicate OCI roots when their blobs already exist.
        settings["tags"] = [.string(target.primaryTag.reference)]
        settings["output"] = [["type": "oci", "dest": .string(archive.path)]]
        archives.append((archive, target))
      }
      settings["secret"] = try .array(
        target.secrets.enumerated().map { offset, secret in
          let path: String
          switch secret.input {
          case .file(let source):
            path = source
            permissions.insert("fs.read=" + path)
          case .data(let contents):
            let staged = workspace.appendingPathComponent("secret-\(index)-\(offset)")
            guard
              manager.createFile(
                atPath: staged.path, contents: contents, attributes: [.posixPermissions: 0o600])
            else { throw ComposeError("could not stage build secret '\(secret.id)'") }
            path = staged.path
          }
          return ["id": .string(secret.id), "src": .string(path)]
        })
      let context = settings["context"].string ?? "."
      if let path = localContextPath(context) { permissions.insert("fs.read=" + path) }
      for context in settings["contexts"].object.values.compactMap(\.string) {
        if let path = localContextPath(context) { permissions.insert("fs.read=" + path) }
      }
      if let recipe = settings["dockerfile"].string, settings["dockerfile-inline"].isNull {
        if let path = localContextPath(recipe) {
          permissions.insert("fs.read=" + path)
        } else if context.hasPrefix("cwd://"), let path = localContextPath(context),
          !recipe.contains("://")
        {
          let directory = URL(fileURLWithPath: path, isDirectory: true)
          permissions.insert("fs.read=" + absolutePath(recipe, relativeTo: directory))
        }
      }
      for (field, attribute, access) in [
        ("cache-from", "src", "fs.read="), ("cache-to", "dest", "fs.write="),
      ] {
        for entry in settings[field].strings {
          if let path = Self.localCachePath(entry, attribute: attribute) {
            permissions.insert(access + absolutePath(path, relativeTo: projectDirectory, home: nil))
          }
        }
      }
      for entitlement in settings["entitlements"].strings { permissions.insert(entitlement) }
      let ssh = settings["ssh"].strings
      if ssh.isEmpty && (context.hasPrefix("ssh://") || context.hasPrefix("git@")) {
        permissions.insert("ssh")
      }
      for identity in ssh {
        if let separator = identity.firstIndex(of: "="),
          separator != identity.index(before: identity.endIndex)
        {
          for path in identity[identity.index(after: separator)...].split(separator: ",") {
            permissions.insert(
              "fs.read=" + absolutePath(String(path), relativeTo: projectDirectory))
          }
        } else {
          permissions.insert("ssh")
        }
      }
      targetDefinitions[target.id] = settings
    }
    let definition: Value = [
      "group": ["default": ["targets": .array(targets.map { .string($0.id) })]],
      "target": .object(targetDefinitions),
    ]
    let data = Data(try BakePlan.escapingStrings(definition).json().utf8)
    guard
      manager.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
    else { throw ComposeError("could not write Buildx Bake plan") }

    var environment = ProcessInfo.processInfo.environment
    if let path = DockerBuildProxy.configuredDirectory(in: environment) {
      environment["DOCKER_CONFIG"] = path
    }
    environment["BUILDX_NO_DEFAULT_ATTESTATIONS"] = "1"
    environment["BUILDX_BAKE_FILE_RELATIVE_PATHS"] = "0"
    let progress = mode == .json ? "rawjson" : mode.rawValue
    var arguments = [
      "buildx", "bake", "--builder", builder, "--file", file.path, "--progress", progress,
    ]
    arguments += parallelArguments(cli, environment: environment)
    for permission in permissions.sorted() {
      arguments += ["--allow", permission]
    }
    _ = try runBuildTool(
      "docker", arguments, in: projectDirectory, environment: environment,
      output: quiet && !check ? .discard : .inherit, suppressDiagnostics: progressMode == .json,
      cancellation: cli.watchCancellation)
    for (archive, _) in archives {
      guard
        (try? archive.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
          .map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true
      else { throw ComposeError("Buildx builder '\(builder)' did not export an OCI image") }
    }
    for (archive, target) in archives {
      let load = ["image", "load", "--input", archive.path]
      do {
        try cli.runProgressCommand(load)
      } catch let error as ComposeError where error.description.isEmpty {
        throw ComposeError("container image load failed for Buildx output", code: error.code)
      }
      for tag in target.additionalTags {
        try cli.runProgressCommand([
          "image", "tag", "--", target.primaryTag.reference, tag.reference,
        ])
      }
    }
  }

  private func parallelArguments(_ cli: AppleCLI, environment: [String: String]) -> [String] {
    guard parallelLimit > 0, parallelLimit < targets.count + contextTargets.count else { return [] }
    let linked = targets.contains { target in
      target.settings["contexts"].object.values.contains {
        $0.string?.hasPrefix("target:") == true
      }
    }
    if linked {
      cli.progressWarning(
        "Buildx cannot limit parallelism for linked build targets. Ignoring the parallel limit",
        resource: .compose, text: "Ignoring parallel limit")
      return []
    }
    let version = try? runBuildTool(
      "docker", ["buildx", "version"], in: projectDirectory, environment: environment,
      output: .capture,
      suppressDiagnostics: true, cancellation: cli.watchCancellation)
    if let version,
      let match = version.firstMatch(of: #/\bv(?<major>[0-9]+)\.(?<minor>[0-9]+)\.[0-9]+\b/#),
      let major = Int(match.major), let minor = Int(match.minor),
      major > 0 || minor >= 38
    {
      return ["--jobs", String(parallelLimit)]
    }
    cli.progressWarning(
      "Limiting build concurrency requires Buildx 0.38 or later. Ignoring the parallel limit",
      resource: .compose, text: "Ignoring parallel limit")
    return []
  }

  private func localContextPath(_ context: String) -> String? {
    let path: String
    if context.hasPrefix("cwd://") {
      path = String(context.dropFirst("cwd://".count))
    } else if context.hasPrefix("oci-layout://") {
      var layout = context.dropFirst("oci-layout://".count)
      if let selector = layout.lastIndex(of: "@"),
        layout[layout.index(after: selector)...].wholeMatch(
          of: #/[a-zA-Z][a-zA-Z0-9]*(?:[+._-][a-zA-Z][a-zA-Z0-9]*)*:[a-fA-F0-9]{32,}/#) != nil
      {
        layout = layout[..<selector]
      }
      if let selector = layout.lastIndex(of: ":"),
        layout[layout.index(after: selector)...].wholeMatch(
          of: #/[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}/#) != nil
      {
        layout = layout[..<selector]
      }
      path = String(layout)
    } else if context.hasPrefix("/") {
      path = context
    } else {
      return nil
    }
    guard !path.isEmpty else { return nil }
    return absolutePath(path, relativeTo: projectDirectory, home: nil)
  }

  private static func localCachePath(_ entry: String, attribute: String) -> String? {
    guard let cache = BuildCache(entry), cache.type == "local",
      let path = cache.attributes[attribute], !path.isEmpty
    else { return nil }
    return path
  }

  private static func secrets(for build: Value, project: Project) throws -> [Secret] {
    var ids: Set<String> = []
    return try build["secrets"].array.map { reference in
      let name = reference["source"].string ?? reference.string ?? ""
      let id = reference["target"].string ?? name
      guard !id.isEmpty, !id.contains("\0"), ids.insert(id).inserted else {
        throw ComposeError("invalid or repeated build secret id '\(id)'")
      }
      let definition = project.model["secrets"][name]
      guard definition["external"].bool != true, definition["external"].object.isEmpty else {
        throw ComposeError("external build secret '\(name)' requires a file or environment source")
      }
      if let source = definition["file"].string {
        let path = absolutePath(source, relativeTo: project.directory)
        try ImageBuild.checkFile(path, purpose: "build secret '\(name)' file")
        return Secret(id: id, input: .file(path))
      }
      if let variable = definition["environment"].string {
        guard let value = project.resourceValue("secrets", name) else {
          throw ComposeError("build secret '\(name)' requires environment variable \(variable)")
        }
        return Secret(id: id, input: .data(Data(value.utf8)))
      }
      throw ComposeError("build secret '\(name)' requires a file or environment source")
    }
  }

}
