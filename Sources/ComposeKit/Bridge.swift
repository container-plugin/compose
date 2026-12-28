import Darwin
import Foundation

struct Bridge {
  let options: Options
  let cli: AppleCLI
  private static let defaultImage = "docker/compose-bridge-kubernetes"
  private static let label = "com.docker.compose.bridge"

  func run() async throws {
    guard !cli.dryRun else {
      throw ComposeError("--dry-run is not supported by \(options.command)")
    }
    switch options.command {
    case "bridge convert" where options.arguments.isEmpty:
      try await convert()
    case "bridge transformations create" where options.arguments.count == 1:
      try create(options.arguments[0])
    case "bridge transformations list" where options.arguments.isEmpty:
      try cli.withInterruptibleCommands { try list(using: $0) }
    default:
      throw ComposeError("invalid arguments for \(options.command)", code: 2)
    }
  }

  private func list(using cli: AppleCLI) throws {
    let format = options.value("format") ?? "table"
    let quiet = options.has("quiet")
    let json = ["json", "{{json.}}"].contains(format.lowercased())
    guard case .array(let images) = try cli.json(["image", "list", "--format", "json"]) else {
      throw ComposeError("expected a JSON array from container image list")
    }
    var rows: [Value] = []
    for image in images {
      let variants = image["variants"].array
      guard
        let variant = variants.first(where: {
          $0["config"]["config"]["Labels"][Self.label] == "transformation"
        })
      else { continue }
      let config = image["configuration"]
      guard let reference = config["name"].string, let id = config["descriptor"]["digest"].string
      else {
        throw ComposeError("invalid transformation image descriptor")
      }
      let size = variant["size"].int ?? 0
      if quiet {
        print(reference)
      } else if json {
        rows.append([
          "Id": .string(id), "RepoTags": [.string(reference)], "Size": .int(size),
          "Labels": variant["config"]["config"]["Labels"],
        ])
      } else {
        let name = OperationImageReference(reference)
        let shortID = id.split(separator: ":").last?.prefix(12) ?? ""
        rows.append([
          "Id": .string(String(shortID)),
          "Repository": .string(name.repository.isEmpty ? "<none>" : name.repository),
          "Tag": .string(name.tag.isEmpty ? "<none>" : name.tag),
          "Size": .string(operationByteSize(size)),
        ])
      }
    }
    if quiet { return }
    try printOperationOutput(
      rows,
      columns: [("Id", "IMAGE ID"), ("Repository", "REPO"), ("Tag", "TAGS"), ("Size", "SIZE")],
      format: format, jsonArray: true)
  }

  private func create(_ path: String) throws {
    let image = options.value("from").flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultImage
    let source = try ImageTarget(image, platform: nil)
    let output = try BridgeOutput(path, allowReplacement: false, confirm: false)
    try output.write(using: cli) { cli, work, result in
      let context = work.appendingPathComponent("context")
      let exported = work.appendingPathComponent("export")
      try FileManager.default.createDirectory(at: context, withIntermediateDirectories: false)
      let recipe = """
        FROM scratch
        COPY --from=\(source.reference) /templates/ /templates/
        """
      try recipe.write(
        to: context.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
      // Apple's output parser treats commas and equals signs as delimiters.
      let needsRelativeDestination = exported.path.contains { $0 == "," || $0 == "=" }
      let destination = needsRelativeDestination ? exported.lastPathComponent : exported.path
      try cli.run(
        ["build", "--output", "type=local,dest=\(destination)", context.path],
        in: needsRelativeDestination ? work : nil)
      let platforms = try FileManager.default.contentsOfDirectory(
        at: exported, includingPropertiesForKeys: nil)
      guard platforms.count == 1, let root = platforms.first else {
        throw ComposeError("expected templates for one build platform")
      }
      let templates =
        root.lastPathComponent == "templates" ? root : root.appendingPathComponent("templates")
      let metadata = try templates.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard metadata.isDirectory == true, metadata.isSymbolicLink == false,
        templates.resolvingSymlinksInPath().path.hasPrefix(
          exported.resolvingSymlinksInPath().path + "/")
      else { throw ComposeError("the transformation image has no templates directory") }
      try FileManager.default.moveItem(
        at: templates, to: result.appendingPathComponent("templates"))
      let dockerfile = """
        FROM docker/compose-bridge-transformer
        LABEL \(Self.label)=transformation
        COPY templates /templates

        """
      try dockerfile.write(
        to: result.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
    }
    print("Transformer created in \(output.directory.path)")
  }

  private func convert() async throws {
    let project = try await ProjectLoader(options: options).load()
    let images = options.values("transformation")
    let transformers = try (images.isEmpty ? [Self.defaultImage] : images).map {
      try ImageTarget($0, platform: nil)
    }
    let templates = options.value("templates").flatMap {
      $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL
    }
    if let templates, try templates.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true {
      throw ComposeError("--templates requires a directory")
    }
    let files = BridgeFileResource.inputs(in: project.model)
    let output = try BridgeOutput(
      options.value("output") ?? "out", allowReplacement: true, confirm: options.has("yes"),
      inputs: [project.directory] + Array(project.inputFiles) + files.map(\.url),
      inputTree: templates)
    try output.write(using: cli) { cli, work, result in
      let engine = Engine(project: project, options: options, cli: cli)
      let input = work.appendingPathComponent("in")
      let model = try engine.bridgeModel(files: files)
      let contents = try ComposeYAML.render(model)
      try RuntimeFile(
        location: input.appendingPathComponent("compose.yaml"), contents: Data(contents.utf8),
        mode: 0o600
      ).install()
      var arguments = ["--rm", "--network", "none", "--user", String(getuid())]
      var needsNativeLaunch = false
      for (directory, target, readOnly) in [
        (input, "/in", true), (result, "/out", false), (templates, "/templates", true),
      ] {
        guard let directory else { continue }
        let path = directory.path
        if !path.contains(":") {
          arguments += ["--volume", "\(path):\(target)\(readOnly ? ":ro" : "")"]
        } else if !path.contains(",") && !path.contains("=") {
          let suffix = readOnly ? ",readonly" : ""
          arguments += ["--mount", "type=bind,source=\(path),target=\(target)\(suffix)"]
        } else {
          let mount = NativeMount(
            source: .bind(path), target: target, options: readOnly ? ["ro"] : [])
          arguments += ["--filesystem", try mount.argument()]
          needsNativeLaunch = true
        }
      }
      if ProcessInfo.processInfo.environment["LICENSE_AGREEMENT"] == "true" {
        arguments += ["--env", "LICENSE_AGREEMENT=true"]
      }
      for transformer in transformers {
        var launch = ["run"]
        if needsNativeLaunch {
          if try engine.imageMetadata(transformer.reference) == nil {
            try cli.run(["image", "pull", transformer.reference])
          }
          launch = [NativeCommand.run.rawValue, "--name", UUID().uuidString.lowercased()]
        }
        try cli.run(launch + arguments + [transformer.reference])
      }
    }
  }
}

private struct BridgeFileResource {
  let kind: String
  let name: String
  let url: URL

  static func inputs(in model: Value) -> [Self] {
    ["configs", "secrets"].flatMap { kind in
      model[kind].object.compactMap { name, entry in
        guard entry["external"] != true, let path = entry["file"].string else { return nil }
        return Self(kind: kind, name: name, url: URL(fileURLWithPath: path))
      }
    }
  }
}

extension Engine {
  fileprivate func bridgeModel(files: [BridgeFileResource]) throws -> Value {
    var model = displayModel(project.model, yaml: true)
    var inspected: [String: ImageInspection] = [:]
    var imagePorts: [ImageTarget: Set<String>] = [:]
    for name in project.services.keys.sorted() {
      let service = try ImageService(name, project: project)
      let target = service.target
      if imagePorts[target] == nil {
        var metadata = try inspectImage(target.reference, cache: &inspected)
        if metadata.digest(for: target) == nil && service.hasImage {
          var pull = ["image", "pull"]
          if let platform = target.platform { pull += ["--platform", platform.description] }
          try cli.run(pull + [target.reference])
          inspected.removeValue(forKey: target.lookupKey)
          metadata = try inspectImage(target.reference, cache: &inspected)
          guard metadata.digest(for: target) != nil else {
            throw ComposeError("cannot inspect \(target) after pulling it")
          }
        }
        if metadata.digest(for: target) == nil {
          warn("Build \(name) to include its image's exposed ports")
        }
        let ports = try metadata.config(for: target)["ExposedPorts"].object.keys
        imagePorts[target] = Set(ports.map { String($0.prefix { $0 != "/" }) })
      }
      var exposed = imagePorts[target] ?? []
      exposed.formUnion(service.config["expose"].strings)
      exposed.formUnion(service.config["ports"].array.compactMap { $0["target"].string })
      model["services"][name]["image"] = .string(target.reference)
      if !exposed.isEmpty {
        model["services"][name]["expose"] = .array(exposed.sorted().map(Value.string))
      }
    }
    for (key, entry) in model["secrets"].object
    where entry["external"] != true && entry["file"].string == nil {
      if let text = project.resourceValue("secrets", key) {
        model["secrets"][key]["content"] = .string(text)
      }
    }
    for file in files {
      model[file.kind][file.name]["content"] = .string(
        try String(contentsOf: file.url, encoding: .utf8))
    }
    return model
  }
}
