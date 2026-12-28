import Foundation

final class PublishSources {
  struct Group: Hashable {
    let files: [String]
    let directory: String
  }

  private enum Role: String {
    case project, include, extends
  }

  private struct Source {
    let file: String
    let name: String
    let directory: URL
    let environment: [String: String]
    let scope: String
    let ancestors: Set<String>
    let role: Role
  }

  private let withEnvironment: Bool
  private var root = URL.currentDirectory()
  private var pending: [Source] = []
  private var namedSources = Set<String>()
  private var includedLayers = [Group: Set<String>]()
  var groups = [Group: [String: Set<String>]]()
  private var sources: [OCIBlob] = []
  private var auxiliary = [String: String]()
  private var findings = Set<String>()

  init(withEnvironment: Bool) {
    self.withEnvironment = withEnvironment
  }

  func stage(
    _ files: [String], directory: URL, environment: [String: String],
    reader: inout ProjectDocuments
  ) async throws {
    root = directory.resolvingSymlinksInPath()
    let ancestors = Set(files.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
    for file in files {
      let source = Source(
        file: file, name: file == "-" ? "stdin.yaml" : URL(fileURLWithPath: file).lastPathComponent,
        directory: directory, environment: environment, scope: "", ancestors: ancestors,
        role: .project)
      sources.append(try await layer(source, reader: &reader))
    }
    var index = 0
    while index < pending.count {
      let source = pending[index]
      index += 1
      sources.append(try await layer(source, reader: &reader))
    }
    pending.removeAll()
  }

  func layers(for project: Project, confirmed: Bool) throws -> [OCIBlob] {
    var buildOnly: [String] = []
    for kind in ["services", "jobs"] {
      for (name, entry) in project.model[kind].object {
        if entry["image"].string == nil && !entry["build"].isNull { buildOnly.append(name) }
        for mount in entry["volumes"].array where mount["type"] == "bind" {
          findings.insert(
            "\(kind).\(name) declares a bind mount at \(mount["target"].string ?? "")")
        }
      }
    }
    guard buildOnly.isEmpty else {
      throw ComposeError(
        "cannot publish build-only services or jobs without an image: \(buildOnly.sorted().joined(separator: ", "))"
      )
    }
    if !confirmed && !findings.isEmpty {
      for finding in findings.sorted() { warn(finding) }
      warn("The artifact will include these declarations. Continue publishing? [y/N]")
      guard let response = readLine()?.lowercased(), ["y", "yes"].contains(response) else {
        throw ComposeError("publication cancelled", code: 130)
      }
    }
    var result = sources
    for (name, file) in auxiliary.sorted(by: { $0.key < $1.key }) {
      let data = try Data(contentsOf: URL(fileURLWithPath: file))
      var annotations = ComposeMedia.version
      annotations[ComposeMedia.environmentName] = name
      result.append(OCIBlob(data, type: ComposeMedia.environment, annotations: annotations))
    }
    return result
  }

  func addImageOverrides(_ images: Value, for project: Project, to layers: inout [OCIBlob]) throws {
    let rootGroup = Group(files: project.files, directory: project.directory.path)
    var rootImages: Value = [:]
    var includedImages = [String: Value]()
    for (group, kinds) in groups {
      var overrides: Value = [:]
      for (kind, names) in kinds {
        for name in names where !images[kind][name].isNull {
          overrides[kind][name] = images[kind][name]
        }
      }
      if group == rootGroup {
        rootImages = overrides
      } else if let files = includedLayers[group] {
        for name in files { includedImages[name] = overrides }
      } else if !overrides.object.isEmpty {
        throw ComposeError("cannot locate staged include for image digest overrides")
      }
    }
    for (index, layer) in layers.enumerated() {
      guard let annotations = layer.descriptor.annotations,
        annotations[ComposeMedia.extends] != nil, let name = annotations[ComposeMedia.fileName],
        let overrides = includedImages[name], !overrides.object.isEmpty
      else { continue }
      let yaml = try ComposeYAML.render(overrides)
      let data = layer.bytes + Data(("\n---\n" + yaml).utf8)
      layers[index] = OCIBlob(data, type: ComposeMedia.file, annotations: annotations)
    }
    var annotations = ComposeMedia.version
    annotations[ComposeMedia.fileName] = "image-digests.yaml"
    let data = Data(try ComposeYAML.render(rootImages).utf8)
    layers.append(OCIBlob(data, type: ComposeMedia.file, annotations: annotations))
  }

  private func layer(
    _ source: Source, reader: inout ProjectDocuments
  ) async throws -> OCIBlob {
    let documents = try reader.readFile(source.file)
    let boundary =
      reader.oci.root(containing: source.file)
      ?? reader.git.root(containing: source.file) ?? root
    var rendered: [String] = []
    for document in documents {
      let input: Value =
        source.role == .extends && !document["include"].isNull
        ? .object(document.object.filter { $0.key != "include" }) : document
      let remote = try await loadOCIFiles(in: input, from: source, reader: &reader)
      let document = try ArtifactFile.rewrite(input) { include in
        try stageInclude(include, from: source, boundary: boundary, remote: remote, reader: &reader)
      } transform: { reference, key, path in
        let path = try expanded(path, in: source, field: key)
        switch reference {
        case .parent:
          let file: URL
          let directory: URL
          if let loaded = remote[path] {
            file = loaded
            directory = loaded.deletingLastPathComponent()
          } else if GitProject.accepts(path) {
            let loaded = try reader.loadGit(path)
            file = URL(fileURLWithPath: loaded.file)
            directory = loaded.root
          } else {
            file = try local(
              path, in: source.directory, boundary: boundary, field: "\(key).extends.file")
            directory = file.deletingLastPathComponent()
          }
          return schedule(
            file, directory: directory, environment: source.environment,
            scope: source.scope, ancestors: source.ancestors, role: .extends)
        case .environment(let required):
          let field = "\(key).env_file"
          let requirement = try expanded(required, in: source, field: "\(field).required")
          let optional = ["false", "no", "n", "off"].contains(requirement.lowercased())
          let file = try local(
            path, in: source.directory, boundary: boundary, field: field, optional: optional)
          let name = digest(file.path) + ".env"
          if withEnvironment {
            if FileManager.default.fileExists(atPath: file.path) { auxiliary[name] = file.path }
          } else {
            findings.insert("\(field) contents stay local. Use --with-env to publish them")
          }
          return name
        case .labels:
          let field = "\(key).label_file"
          let file = try local(path, in: source.directory, boundary: boundary, field: field)
          let name = digest(file.path) + ".labels"
          findings.insert("\(field) will be published as a readable file")
          auxiliary[name] = file.path
          return name
        }
      }
      inspect(document, path: [])
      rendered.append(try ComposeYAML.render(document, preservingDirectives: true))
    }
    var annotations = ComposeMedia.version
    annotations[ComposeMedia.fileName] = source.name
    if source.role != .project { annotations[ComposeMedia.extends] = "true" }
    return OCIBlob(
      Data(rendered.joined(separator: "\n---\n").utf8), type: ComposeMedia.file,
      annotations: annotations)
  }

  private func loadOCIFiles(
    in document: Value, from source: Source, reader: inout ProjectDocuments
  ) async throws -> [String: URL] {
    var references = Set<String>()
    _ = try ArtifactFile.rewrite(document) { include in
      for value in include.paths {
        let path = try expanded(value, in: source, field: "include.path")
        if OCIProject.accepts(path) { references.insert(path) }
      }
      return include
    } transform: { reference, key, value in
      if case .parent = reference {
        let path = try expanded(value, in: source, field: "\(key).extends.file")
        if OCIProject.accepts(path) { references.insert(path) }
      }
      return value
    }
    var files: [String: URL] = [:]
    for path in references.sorted() {
      files[path] = URL(fileURLWithPath: try await reader.loadOCI(path))
    }
    return files
  }

  private func stageInclude(
    _ include: ArtifactInclude, from source: Source, boundary: URL,
    remote: [String: URL], reader: inout ProjectDocuments
  ) throws -> ArtifactInclude {
    let files = try include.paths.map { value in
      let path = try expanded(value, in: source, field: "include.path")
      if let loaded = remote[path] { return loaded }
      if GitProject.accepts(path) {
        return URL(fileURLWithPath: try reader.loadGit(path).file)
      }
      return try local(path, in: source.directory, boundary: boundary, field: "include.path")
    }
    try reader.validateImplicitIncludeDirectory(include, files: files.map(\.path))
    let identities = Set(files.map { $0.resolvingSymlinksInPath().path })
    guard identities.isDisjoint(with: source.ancestors) else {
      throw ComposeError("circular include in Compose project")
    }
    let directory =
      try include.directory.map {
        try local(
          expanded($0, in: source, field: "include.project_directory"),
          in: source.directory, boundary: boundary, field: "include.project_directory",
          directory: true)
      } ?? files[0].deletingLastPathComponent()
    let explicit = try include.environmentSources {
      try expanded($0, in: source, field: "include.env_file")
    }
    var environmentFiles = try (explicit ?? []).map {
      try local(
        $0, in: source.directory, boundary: boundary, field: "include.env_file", expandHome: false)
    }
    if explicit == nil {
      let includeBoundary =
        reader.oci.root(containing: files[0].path)
        ?? reader.git.root(containing: files[0].path) ?? boundary
      let dotenv = try local(
        ".env", in: directory, boundary: includeBoundary, field: "include.env_file", optional: true)
      if FileManager.default.fileExists(atPath: dotenv.path) { environmentFiles = [dotenv] }
    }
    let environment = try loadEnvironment(
      environmentFiles, defaultDirectory: nil, base: source.environment)
    let scope = digest(
      [
        source.scope, directory.path, files.map(\.path).joined(separator: "\0"),
        environmentFiles.map(\.path).joined(separator: "\0"),
      ].joined(separator: "\0\0"))
    var rewritten = include
    rewritten.paths = files.map {
      schedule(
        $0, directory: directory, environment: environment, scope: scope,
        ancestors: source.ancestors.union(identities), role: .include)
    }
    let group = Group(files: files.map(\.path), directory: directory.path)
    includedLayers[group, default: []].insert(rewritten.paths[files.count - 1])
    rewritten.directory = nil
    rewritten.environmentFiles = []
    if withEnvironment {
      for file in environmentFiles {
        let name = digest(file.path) + ".env"
        auxiliary[name] = file.path
        rewritten.environmentFiles.append(name)
      }
    } else if !environmentFiles.isEmpty {
      findings.insert("include.env_file contents stay local. Use --with-env to publish them")
    }
    return rewritten
  }

  private func schedule(
    _ file: URL, directory: URL, environment: [String: String], scope: String,
    ancestors: Set<String>, role: Role
  ) -> String {
    let name =
      digest([file.path, directory.path, scope, role.rawValue].joined(separator: "\0")) + ".yaml"
    if namedSources.insert(name).inserted {
      pending.append(
        Source(
          file: file.path, name: name, directory: directory, environment: environment,
          scope: scope, ancestors: ancestors, role: role))
    }
    return name
  }

  private func expanded(_ path: String, in source: Source, field: String) throws -> String {
    var interpolation = Interpolation(environment: source.environment)
    do { return try interpolation.expandString(path) } catch {
      throw ComposeError("cannot resolve the file declaration in \(field)")
    }
  }

  private func local(
    _ path: String, in base: URL, boundary: URL, field: String, directory: Bool = false,
    optional: Bool = false, expandHome: Bool = true
  ) throws -> URL {
    guard !path.isEmpty, !path.contains("://"), !path.hasPrefix("git@"), !path.contains("\0") else {
      throw ComposeError("expected a local path in \(field)")
    }
    let home = expandHome ? ProcessInfo.processInfo.environment["HOME"] : nil
    let url = URL(fileURLWithPath: absolutePath(path, relativeTo: base, home: home))
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    let exists = manager.fileExists(atPath: url.path, isDirectory: &isDirectory)
    var existingAncestor = url
    while !manager.fileExists(atPath: existingAncestor.path), existingAncestor.path != "/" {
      existingAncestor.deleteLastPathComponent()
    }
    let resolved = existingAncestor.resolvingSymlinksInPath()
    guard resolved.pathComponents.starts(with: boundary.pathComponents) else {
      throw ComposeError("expected \(field) inside the publish project directory")
    }
    if !exists {
      if optional { return url }
      throw ComposeError("file not found in \(field)")
    }
    let regular =
      (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    guard directory ? isDirectory.boolValue : regular else {
      throw ComposeError("unexpected file type in \(field)")
    }
    return url
  }

  private static func placeholder(_ value: String) -> Bool {
    value.wholeMatch(of: #/\$(?:[a-zA-Z_][a-zA-Z_0-9]*|\{[a-zA-Z_][a-zA-Z_0-9]*\})/#) != nil
  }

  private func inspect(_ item: Value, path: [String]) {
    if path.count == 4 && path.first == "volumes" && path.suffix(2) == ["driver_opts", "device"]
      && !item.isNull
    {
      findings.insert("\(path.joined(separator: ".")) declares a device on the host")
    }
    switch item {
    case .object(let fields):
      for (key, child) in fields { inspect(child, path: path + [key]) }
    case .array(let children):
      for child in children {
        if ["environment", "labels", "args"].contains(path.last), let line = child.string,
          let separator = line.firstIndex(of: "=")
        {
          inspect(
            .string(String(line[line.index(after: separator)...])),
            path: path + [String(line[..<separator])])
        } else {
          inspect(child, path: path)
        }
      }
    case .reset(let inner), .overrideValue(let inner): inspect(inner, path: path)
    default:
      guard let value = item.string, !value.isEmpty, !Self.placeholder(value) else { return }
      if path.count == 3 && path.first == "configs" && path.last == "content" {
        findings.insert("configs.\(path[1]) contains inline data")
      }
      if mayContainCredential(name: path.last ?? "", value: value) {
        findings.insert("\(path.joined(separator: ".")) may contain a literal credential")
      }
    }
  }
}
