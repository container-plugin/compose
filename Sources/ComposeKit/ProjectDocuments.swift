import Foundation
import JSONSchema

struct ProjectDocuments {
  let options: Options
  private(set) var git: GitProject
  private(set) var oci: OCIProject

  struct Document {
    let file: String
    let value: Value
  }

  private var cache: [String: [Value]] = [:]
  private var scopedResourceValues: [String: [String: [String: String]]] = [:]
  private(set) var resourceValues: [String: [String: String]] = [:]
  private(set) var inputFiles = Set<URL>()
  private(set) var publicationGroups: [PublishSources.Group: [String: Set<String>]] = [:]

  init(options: Options, git: GitProject, oci: OCIProject) {
    self.options = options
    self.git = git
    self.oci = oci
  }

  mutating func read(_ files: [String]) throws -> [Document] {
    var documents: [Document] = []
    for file in files {
      do {
        for document in try readFile(file) where !document.isNull {
          guard case .object = document else {
            throw ComposeError("top-level object must be a mapping")
          }
          documents.append(Document(file: file, value: document))
        }
      } catch { throw ComposeError("\(file): \(error.localizedDescription)") }
    }
    return documents
  }

  mutating func readFile(_ file: String) throws -> [Value] {
    if let stored = cache[file] { return stored }
    let contents: String
    if file == "-" {
      let data = FileHandle.standardInput.readDataToEndOfFile()
      guard let input = String(data: data, encoding: .utf8) else {
        throw ComposeError("expected UTF-8 on stdin")
      }
      contents = input
    } else {
      contents = try String(contentsOfFile: file, encoding: .utf8)
      inputFiles.insert(URL(fileURLWithPath: file))
    }
    let parsed = try ComposeYAML.parse(contents)
    cache[file] = parsed
    return parsed
  }

  mutating func loadGit(_ reference: String) throws -> (file: String, root: URL) {
    try git.load(reference)
  }

  mutating func loadOCI(_ reference: String) async throws -> String {
    try await oci.load(reference)
  }

  mutating func resolve(
    _ documents: [Document], files: [String], directory: URL,
    environment: [String: String], ancestors: Set<String>
  ) async throws -> Value {
    let rootEnvironment =
      options.rendersUninterpolatedModel
      ? environment.filter { $0.key == "COMPOSE_PROJECT_NAME" } : environment
    var model = try await merge(
      documents, files: files, directory: directory, environment: rootEnvironment,
      ancestors: ancestors)
    guard model.object.keys.contains(where: { $0 != "version" }) else {
      throw ComposeError("empty Compose file")
    }
    if options.configListing == .variables {
      var fields = model.object
      try VariableModel(options: options, directory: directory).canonicalize(&fields)
      return .object(fields)
    }

    try Project.validateResources(model)
    for kind in ["services", "jobs"]
    where !model[kind].isNull || (kind == "services" && !options.rendersUninterpolatedModel) {
      var entries: Object = [:]
      for (name, item) in model[kind].object {
        do {
          let service = try Normalization(
            path: "\(kind).\(name)", directory: directory, options: options,
            environment: environment
          ).normalizeService(item)
          entries[name] = service
          if !options.has("no-normalize"), item.object["network_mode"] == nil,
            item.object["provider"] == nil, service["networks"].object["default"] != nil,
            model["networks"].object["default"] == nil
          {
            model["networks"]["default"] = [:]
          }
        } catch { throw ComposeError("\(kind).\(name): \(error.localizedDescription)") }
      }
      model[kind] = .object(entries)
    }

    try recordResourceValues(model, environment: rootEnvironment)
    for (kind, entries) in scopedResourceValues {
      for (key, values) in entries {
        if let variable = model[kind][key]["environment"].string, let value = values[variable] {
          resourceValues[kind, default: [:]][key] = value
        }
      }
    }
    if !options.has("no-path-resolution") {
      rebaseResources(in: &model, from: directory, to: nil)
    }
    return model
  }

  func validateImplicitIncludeDirectory(_ include: ArtifactInclude, files: [String]) throws {
    guard include.directory == nil, let first = files.first, git.root(containing: first) == nil
    else { return }
    if files.dropFirst().contains(where: { git.root(containing: $0) != nil }) {
      throw ComposeError("include.project_directory is required for a Git override of a local file")
    }
  }

  private mutating func importIncludes(
    into model: inout Value, directory: URL, environment: [String: String], ancestors: Set<String>
  ) async throws {
    guard let declaration = model.object["include"] else { return }
    model = .object(model.object.filter { $0.key != "include" })
    let includes: Value
    switch declaration {
    case .reset, .null: return
    case .overrideValue(let value): includes = value
    default: includes = declaration
    }
    guard case .array(let entries) = includes else {
      throw ComposeError("include must be a sequence")
    }
    for item in entries {
      if case .reset = item { continue }
      let include = try ArtifactInclude(item)
      var paths: [String] = []
      for path in include.paths {
        if GitProject.accepts(path) {
          paths.append(try loadGit(path).file)
        } else if OCIProject.accepts(path) {
          paths.append(try await loadOCI(path))
        } else {
          paths.append(absolutePath(path, relativeTo: directory))
        }
      }
      guard let first = paths.first else { throw ComposeError("include requires a path") }
      try validateImplicitIncludeDirectory(include, files: paths)
      let base =
        include.directory.map {
          URL(fileURLWithPath: absolutePath($0, relativeTo: directory), isDirectory: true)
        } ?? URL(fileURLWithPath: first).deletingLastPathComponent()
      let envFiles = include.environmentSources?.map {
        URL(fileURLWithPath: absolutePath($0, relativeTo: directory, home: nil))
      }
      let scope = try loadEnvironment(
        envFiles ?? [], defaultDirectory: envFiles == nil ? base : nil, base: environment,
        recordInput: { inputFiles.insert($0) })
      let child = try read(paths)
      var included = try await merge(
        child, files: paths, directory: base, environment: scope, ancestors: ancestors)
      if options.configListing != .variables {
        let destination = include.directory?.hasPrefix("/") == true ? nil : directory
        for kind in ["services", "jobs"] {
          for (name, item) in included[kind].object {
            var service = try rebase(item, from: base, to: destination, environment: scope)
            if case .array = service["environment"] {
              service["environment"] = ServiceEnvironment.declarations(
                service["environment"], from: scope)
            }
            included[kind][name] = service
          }
        }
        try recordResourceValues(included, environment: scope)
        rebaseResources(
          in: &included, from: base,
          to: options.has("no-path-resolution") ? destination : nil)
      }
      for kind in ["services", "networks", "volumes", "configs", "secrets", "models", "jobs"] {
        for (key, entry) in included[kind].object {
          if let existing = model[kind].object[key] {
            if existing != entry {
              let path = [kind, key]
              let merged = try ComposeMerge.merge(entry, existing, path: path)
              model[kind][key] = restoreSequences(
                merged, from: AssignmentLayers(base: entry, overlay: existing))
            }
          } else {
            model[kind][key] = entry
          }
        }
      }
    }
  }

  private mutating func recordResourceValues(
    _ model: Value, environment: [String: String]
  ) throws {
    for kind in ["secrets", "configs"] {
      for (key, resource) in model[kind].object {
        guard let variable = resource["environment"].string, let value = environment[variable]
        else { continue }
        if let existing = scopedResourceValues[kind]?[key]?[variable], existing != value {
          throw ComposeError("included \(kind).\(key) has conflicting environment values")
        }
        scopedResourceValues[kind, default: [:]][key, default: [:]][variable] = value
      }
    }
  }

  private func rebaseResources(in model: inout Value, from directory: URL, to destination: URL?) {
    for (key, volume) in model["volumes"].object
    where volume["driver"] == "local" && volume["driver_opts"]["o"] == "bind" {
      if case .string(let device) = volume["driver_opts"]["device"] {
        model["volumes"][key]["driver_opts"]["device"] = .string(
          rebasedPath(device, from: directory, to: destination, preserveWindows: true))
      }
    }
    for kind in ["secrets", "configs"] {
      for (key, resource) in model[kind].object {
        if let path = resource["file"].string {
          model[kind][key]["file"] = .string(
            rebasedPath(path, from: directory, to: destination, preserveWindows: true))
        }
      }
    }
  }

  enum EnvironmentScope {
    case all
    case selected(Set<String>)
    case withoutFiles
    case existingStart
    case provider

    func readsFiles(for service: Value) -> Bool {
      switch self {
      case .all, .selected: true
      case .withoutFiles: false
      case .existingStart:
        !service["pre_start"].array.isEmpty || !service["models"].object.isEmpty
      case .provider: !service["provider"].isNull
      }
    }
  }

  func resolveServiceEnvironments(in project: inout Project, scope: EnvironmentScope = .all) throws
  {
    let scheduled = options.registersJobs ? project.scheduledWorkloadNames : []
    for kind in ["services", "jobs"] {
      for (name, service) in project.model[kind].object {
        if case .selected(let services) = scope {
          if kind == "services" && !services.contains(name) { continue }
          if kind == "jobs" && !options.registersJobs { continue }
        }
        var resolution = options
        if !scope.readsFiles(for: service) {
          resolution.flags["no-env-resolution"] = []
        }
        let jobDeclaration = kind == "jobs" && !scheduled.contains(name)
        do {
          var inputFiles = Set<URL>()
          project.model[kind][name] = try Self.resolveServiceEnvironment(
            service, in: project, options: resolution,
            source: jobDeclaration ? .jobDeclaration : .service,
            recordInput: { inputFiles.insert($0) })
          project.inputFiles.formUnion(inputFiles)
        } catch {
          throw ComposeError("\(kind).\(name): \(error.localizedDescription)")
        }
      }
    }
  }

  static func resolveServiceEnvironment(
    _ service: Value, in project: Project, options: Options,
    source: ServiceEnvironment.Source = .service, recordInput: (URL) -> Void = { _ in }
  ) throws -> Value {
    func resolve(_ container: Value, as source: ServiceEnvironment.Source) throws -> Value {
      try ServiceEnvironment.resolve(
        container, directory: project.directory, environment: project.environment, options: options,
        source: source, recordInput: recordInput)
    }
    var resolved = try resolve(service, as: source)
    if !options.rendersUninterpolatedModel, case .array(let hooks) = service["pre_start"] {
      resolved["pre_start"] = .array(try hooks.map { try resolve($0, as: .initStep) })
    }
    return resolved
  }

  func selectJob(_ target: String, in project: inout Project) throws {
    let jobs = project.model["jobs"].object
    var pending = [target]
    while let name = pending.popLast() {
      guard project.services[name] == nil, jobs[name] != nil else { continue }
      var service = try project.jobForManualRun(name).object
      var dependencies = service["depends_on"]?.object ?? [:]
      for dependency in dependencies.keys.sorted() {
        if project.disabledJobs.contains(dependency) {
          guard dependencies[dependency]?["required"].bool == false else {
            throw ComposeError("job \(name) depends on disabled job \(dependency)")
          }
          dependencies.removeValue(forKey: dependency)
        } else if jobs[dependency] != nil {
          pending.append(dependency)
        }
      }
      service["depends_on"] = dependencies.isEmpty ? nil : .object(dependencies)
      project.model["services"][name] = .object(service)
    }
  }

  private mutating func merge(
    _ documents: [Document], files: [String], directory: URL, environment: [String: String],
    ancestors: Set<String>, expandReferences: Bool = true
  ) async throws -> Value {
    var interpolation = Interpolation(environment: environment, cli: AppleCLI(options: options))
    var merged: Value = [:]
    for document in documents {
      let file = document.file
      let identity = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
      guard !ancestors.contains(identity) else {
        throw ComposeError("circular include involving \(file)")
      }
      var expanded =
        options.has("no-interpolate")
        ? document.value : try interpolation.expand(document.value)
      if let root = gitPathBoundary(for: file, directory: directory) {
        try validateGitPaths(expanded, directory: directory, root: root)
      }
      if options.configListing == .variables {
        expanded = try VariableModel.prepare(expanded)
      }
      for (name, service) in expanded["services"].object {
        var fields = service.object
        guard let legacy = fields.removeValue(forKey: "x-develop") else { continue }
        if let current = fields["develop"], !current.isNull {
          fields["develop"] = try ComposeMerge.merge(
            legacy, current, path: ["services", name, "develop"])
        } else {
          fields["develop"] = legacy
        }
        expanded["services"][name] = .object(fields)
      }
      if expandReferences {
        if options.command == "publish" {
          let group = PublishSources.Group(files: files, directory: directory.path)
          for kind in ["services", "jobs"] {
            publicationGroups[group, default: [:]][kind, default: []].formUnion(
              expanded[kind].object.keys)
          }
        }
        // Include and extends merges can consume tags that also apply to the earlier documents.
        merged = Self.applyingResets(from: expanded, to: merged) ?? [:]
        try await importIncludes(
          into: &expanded, directory: directory, environment: environment,
          ancestors: ancestors.union([identity]))
        let source = expanded
        for kind in ["services", "jobs"] {
          for (name, service) in source[kind].object where !service["extends"].isNull {
            expanded[kind][name] = try await extended(
              name, kind: kind, from: source, directory: directory,
              environment: environment, file: file, ancestors: [])
          }
        }
      }
      if !options.has("no-interpolate") { try castResourceFlags(in: &expanded) }
      var result = try ComposeMerge.merge(merged, expanded)
      let layers = AssignmentLayers(base: merged, overlay: expanded)
      for kind in ["services", "jobs"] {
        for (name, service) in result[kind].object {
          result[kind][name] = restoreSequences(service, from: layers[kind][name])
        }
      }
      for kind in ["networks", "volumes", "configs", "secrets"] {
        for (name, resource) in result[kind].object where !resource["labels"].isNull {
          let resourceLayers = layers[kind][name]
          result[kind][name] = Self.restoreSequences(
            resource, base: resourceLayers.base, overlay: resourceLayers.overlay, keys: ["labels"])
        }
      }
      if expandReferences && options.configListing != .variables { try validateSchema(result) }
      try canonicalizeResources(in: &result)
      for (name, job) in result["jobs"].object {
        guard case .array(let schedules) = job["triggers"]["schedule"] else { continue }
        result["jobs"][name]["triggers"]["schedule"] = .array(
          schedules.map { entry in
            if case .string = entry { return ["cron": entry] }
            return entry
          })
      }
      for kind in ["services", "jobs"] {
        for (name, service) in result[kind].object {
          let devices = service.object["devices"]
          let field = Normalization(
            path: "\(kind).\(name)", directory: directory, options: options,
            environment: environment)
          var canonical = try field.canonicalizePorts(in: service)
          if options.configListing != .variables, let build = service.object["build"] {
            canonical["build"] = try field.at("build").canonicalBuild(build)
          }
          if options.command == "config", let devices, case .array = devices {
            let expanded = try field.at("devices").mapList(devices) { try $0.canonicalDevice($1) }
            canonical["devices"] = try ComposeMerge.merge(
              .array([]), expanded, path: [kind, name, "devices"])
          }
          result[kind][name] = canonical
        }
      }
      merged = result
    }
    return merged
  }

  private func canonicalizeResources(in model: inout Value) throws {
    let skipNormalization = options.has("no-normalize")
    for kind in ["networks", "volumes", "configs", "secrets"] {
      guard let section = model.object[kind] else { continue }
      switch section {
      case .object(let resources):
        var entries: Object = [:]
        for (name, resource) in resources {
          entries[name] = try canonicalizeResource(resource, at: "\(kind).\(name)")
        }
        model[kind] = .object(entries)
      case .array(let resources) where skipNormalization:
        model[kind] = .array(
          try resources.map { try canonicalizeResource($0, at: "\(kind).[]") })
      default:
        if !skipNormalization { throw ComposeError("\(kind) must be a mapping") }
      }
    }
  }

  private func canonicalizeResource(_ resource: Value, at path: String) throws -> Value {
    if resource.isNull { return resource }
    guard case .object(var fields) = resource else {
      throw ComposeError("\(path) must be a mapping")
    }
    if case .object(let external) = fields["external"] {
      if let name = external["name"] {
        let message = "\(path): external.name is deprecated. Please set name and external: true"
        AppleCLI(options: options).progressWarning(message, resource: .compose, text: message)
        if let current = fields["name"], current != name {
          throw ComposeError("\(path): name and external.name conflict; only use name")
        }
        fields["name"] = name
      }
      fields["external"] = true
    }
    return .object(fields)
  }

  private func castResourceFlags(in document: inout Value) throws {
    for kind in ["networks", "volumes", "configs", "secrets"] {
      let flags =
        kind == "networks"
        ? ["external", "internal", "enable_ipv4", "enable_ipv6", "attachable"] : ["external"]
      for (name, resource) in document[kind].object {
        for flag in flags {
          guard case .string(let text) = resource[flag] else { continue }
          switch text.lowercased() {
          case "true", "yes", "y", "on": document[kind][name][flag] = true
          case "false", "no", "n", "off": document[kind][name][flag] = false
          default: throw ComposeError("\(kind).\(name).\(flag) must be a boolean")
          }
        }
      }
    }
  }

  private static func applyingResets(from overlay: Value, to base: Value) -> Value? {
    switch overlay {
    case .reset, .overrideValue:
      return nil
    case .object(let changes):
      switch base {
      case .object(var fields):
        for (key, value) in changes {
          if let previous = fields[key] {
            fields[key] = applyingResets(from: value, to: previous)
          }
        }
        return .object(fields)
      case .array(let entries):
        return .array(
          entries.filter { entry in
            guard case .string(let text) = entry else { return true }
            let key = String(text.prefix { $0 != "=" })
            guard let overlay = changes[key] else { return true }
            return applyingResets(from: overlay, to: entry) != nil
          })
      default:
        return base
      }
    default:
      return base
    }
  }

  private mutating func extended(
    _ name: String, kind: String, from model: Value, directory: URL, environment: [String: String],
    file: String, ancestors: Set<String>
  ) async throws -> Value {
    let identity = URL(fileURLWithPath: file).resolvingSymlinksInPath().path + "#\(kind)/\(name)"
    guard !ancestors.contains(identity) else {
      throw ComposeError("circular extends involving \(name)")
    }
    guard let service = model[kind].object[name] else {
      throw ComposeError("cannot extend missing \(kind.dropLast()) \(name) in \(file)")
    }
    let directive: Value
    switch service["extends"] {
    case .reset, .null: return service
    case .overrideValue(let value): directive = value
    case let value: directive = value
    }
    guard let parent = directive.string ?? directive["service"].string else {
      throw ComposeError("\(kind).\(name).extends requires a \(kind.dropLast())")
    }
    let source: Value
    let origin: String
    let base: URL
    if let reference = directive["file"].string {
      if GitProject.accepts(reference) {
        (origin, base) = try loadGit(reference)
      } else if OCIProject.accepts(reference) {
        origin = try await loadOCI(reference)
        base = URL(fileURLWithPath: origin).deletingLastPathComponent()
      } else {
        origin = try GitProject.localPath(
          reference, relativeTo: directory, in: gitPathBoundary(for: file, directory: directory))
        base = URL(fileURLWithPath: origin).deletingLastPathComponent()
      }
      let raw = try read([origin])
      source = try await merge(
        raw, files: [origin], directory: base, environment: environment, ancestors: [],
        expandReferences: false)
    } else {
      origin = file
      base = directory
      source = model
    }
    var inherited = try await extended(
      parent, kind: kind, from: source, directory: base, environment: environment, file: origin,
      ancestors: ancestors.union([identity]))
    if directive["file"].string != nil {
      inherited = try rebase(
        inherited, from: base, to: directory,
        environment: environment, addBuildContext: false)
    }
    var local = service.object
    local["extends"] = nil
    let overlay = Value.object(local)
    let result = try ComposeMerge.merge(inherited, overlay, path: [kind, name])
    return restoreSequences(result, from: AssignmentLayers(base: inherited, overlay: overlay))
  }

  private func gitPathBoundary(for file: String, directory: URL) -> URL? {
    guard let checkout = git.root(containing: file) else { return nil }
    return git.root(containing: directory.path) == checkout ? checkout : directory
  }

  private func validateGitPaths(_ model: Value, directory: URL, root: URL) throws {
    func check(_ path: String, expandHome: Bool = true) throws {
      _ = try GitProject.localPath(path, relativeTo: directory, in: root, expandHome: expandHome)
    }
    _ = try ArtifactFile.rewrite(model) { include in
      for path in include.paths where !GitProject.accepts(path) && !OCIProject.accepts(path) {
        try check(path)
      }
      if let path = include.directory { try check(path) }
      for path in include.environmentSources ?? [] {
        try check(path, expandHome: false)
      }
      return include
    } transform: { reference, _, path in
      switch reference {
      case .parent where GitProject.accepts(path) || OCIProject.accepts(path): break
      default: try check(path)
      }
      return path
    }
    for kind in ["secrets", "configs"] {
      for entry in model[kind].object.values {
        if let path = entry["file"].string { try check(path) }
      }
    }
  }

  private struct AssignmentLayers {
    let base: Value
    let overlay: Value

    init(base: Value, overlay: Value) {
      if case .overrideValue(let replacement) = overlay {
        self.base = .null
        self.overlay = replacement
      } else {
        self.base = base
        self.overlay = overlay
      }
    }

    subscript(_ key: String) -> Self {
      Self(base: base[key], overlay: overlay[key])
    }
  }

  private func restoreSequences(_ service: Value, from layers: AssignmentLayers) -> Value {
    var result = Self.restoreSequences(service, base: layers.base, overlay: layers.overlay)
    for (section, keys) in [("build", ["args", "labels"]), ("deploy", ["labels"])]
    where !service[section].isNull {
      let sectionLayers = layers[section]
      result[section] = Self.restoreSequences(
        service[section], base: sectionLayers.base, overlay: sectionLayers.overlay, keys: keys)
    }
    return result
  }

  static func restoreSequences(
    _ service: Value, base: Value, overlay: Value,
    keys: [String] = ["environment", "labels", "annotations", "sysctls"]
  ) -> Value {
    var result = service
    for key in keys {
      guard case .object(let entries) = service[key],
        entries.values.allSatisfy({ $0.isNull || $0.scalarText != nil })
      else { continue }
      let previous = base[key]
      var incoming = overlay[key]
      let merge: Bool
      if case .overrideValue(let replacement) = incoming {
        incoming = replacement
        merge = false
      } else {
        if incoming.isNull { incoming = previous }
        merge = !previous.isNull && !overlay[key].isNull
      }
      if !merge {
        guard case .array = incoming else { continue }
      }
      func assignments(_ source: Value) -> [Value] {
        if case .object(let fields) = source {
          return fields.compactMap { name, value -> String? in
            guard let merged = entries[name] else { return nil }
            if case .reset = value { return nil }
            let item: Value
            if case .overrideValue = value { item = merged } else { item = value }
            return item.resourceScalarText.map { name + "=" + $0 } ?? name
          }.sorted().map(Value.string)
        }
        return source.array.compactMap { entry in
          let item: Value
          if case .overrideValue(let value) = entry { item = value } else { item = entry }
          guard let text = item.string, entries[String(text.prefix { $0 != "=" })] != nil else {
            return nil
          }
          return item
        }
      }
      let inherited = merge ? assignments(previous) : []
      result[key] = ComposeMerge.uniqueAssignments(inherited + assignments(incoming))
    }
    return result
  }

  private func rebasedPath(
    _ name: String, from directory: URL, to destination: URL?, preserveWindows: Bool = false
  ) -> String {
    guard !name.isEmpty, !name.hasPrefix("/"), !preserveWindows || !isWindowsAbsolutePath(name)
    else { return name }
    let absolute = absolutePath(name, relativeTo: directory)
    guard let destination, !name.hasPrefix("~") else { return absolute }
    return relativePath(absolute, to: destination)
  }

  private func relativePath(_ absolute: String, to destination: URL) -> String {
    let origin = destination.absoluteURL.standardized.pathComponents
    let target = URL(fileURLWithPath: absolute).pathComponents
    let shared = zip(origin, target).prefix(while: { $0.0 == $0.1 }).count
    let relative = Array(repeating: "..", count: origin.count - shared) + target.dropFirst(shared)
    return relative.isEmpty ? "." : relative.joined(separator: "/")
  }

  private func rebase(
    _ service: Value, from directory: URL, to destination: URL?,
    environment: [String: String], addBuildContext: Bool = true
  ) throws -> Value {
    let pathDestination = options.has("no-path-resolution") ? destination : nil
    func path(_ name: String, usedInMerge: Bool = false, preserveWindows: Bool = false) -> Value {
      .string(
        rebasedPath(
          name, from: directory, to: usedInMerge ? destination : pathDestination,
          preserveWindows: preserveWindows))
    }
    func containerFiles(_ entry: Value) -> Value {
      var value = entry
      for key in ["env_file", "label_file"] where !value[key].isNull {
        let files: [Value]
        if case .array(let entries) = value[key] { files = entries } else { files = [value[key]] }
        value[key] = .array(
          files.map { entry in
            if let name = entry.string { return path(name, usedInMerge: true) }
            var file = entry
            if let name = file["path"].string { file["path"] = path(name, usedInMerge: true) }
            return file
          })
      }
      return value
    }
    func localContext(_ name: String) -> Bool {
      name != "-" && !name.contains("://")
        && !["service:", "github.com/", "git@"].contains(where: { name.hasPrefix($0) })
    }
    var value = service
    if let build = value["build"].string, localContext(build) {
      value["build"] = path(build)
    } else if case .object(var build) = value["build"] {
      if let context = build["context"]?.string ?? (addBuildContext ? "." : nil),
        localContext(context)
      {
        build["context"] = path(context)
      }
      switch build["additional_contexts"] {
      case .object(let contexts):
        build["additional_contexts"] = .object(
          contexts.mapValues { entry in
            guard let name = entry.scalarText, localContext(name) else { return entry }
            return path(name)
          })
      case .array(let entries):
        build["additional_contexts"] = .array(
          entries.map { entry in
            guard let name = entry.string, localContext(name) else { return entry }
            return path(name)
          })
      default: break
      }
      if let ssh = build["ssh"] {
        func rebaseSSH(_ paths: String) -> String {
          resolveSSHPaths(paths) {
            rebasedPath($0, from: directory, to: pathDestination, preserveWindows: true)
          }
        }
        switch ssh {
        case .array(let entries):
          build["ssh"] = .array(
            entries.map { item in
              guard let text = item.string, let separator = text.firstIndex(of: "=") else {
                return item
              }
              let name = String(text[text.index(after: separator)...])
              return .string(String(text[...separator]) + rebaseSSH(name))
            })
        case .object(let entries):
          build["ssh"] = .object(
            entries.mapValues { entry in
              guard let paths = entry.scalarText else { return entry }
              return .string(rebaseSSH(paths))
            })
        default: break
        }
      }
      value["build"] = .object(build)
    }
    if case .array(let rules) = value["develop"]["watch"] {
      let field = Normalization(
        path: "develop.watch", directory: directory, options: options, environment: environment)
      let physicalDestination = destination.map { directory in
        guard let path = realpath(directory.path, nil) else { return directory }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
      }
      value["develop"]["watch"] = .array(
        try rules.map { rule in
          guard let name = rule["path"].string, !name.isEmpty else { return rule }
          var rule = rule
          if let physicalDestination, !name.hasPrefix("/"), !name.hasPrefix("~") {
            let relative = rebasedPath(name, from: directory, to: destination)
            let absolute = absolutePath(relative, relativeTo: physicalDestination)
            rule["path"] = .string(
              relativePath(try field.watchPath(absolute), to: physicalDestination))
          } else {
            rule["path"] = .string(try field.watchPath(rebasedPath(name, from: directory, to: nil)))
          }
          return rule
        })
    }
    func resolveMounts(_ container: Value) -> Value {
      var value = containerFiles(container)
      if case .array(let mounts) = value["volumes"] {
        value["volumes"] = .array(
          mounts.map { mount in
            var item = mount
            if case .string(let spec) = mount {
              let field = Normalization(
                path: "volumes", directory: directory, options: options, environment: [:])
              guard let decoded = try? field.shortVolume(spec), decoded["type"] == "bind" else {
                return item
              }
              item = .object(decoded)
            }
            if item["type"] == "bind", let source = item["source"].string {
              item["source"] = path(source, preserveWindows: true)
            }
            return item
          })
      }
      return value
    }
    if case .array(let hooks) = value["pre_start"] {
      value["pre_start"] = .array(hooks.map(resolveMounts))
    }
    return resolveMounts(value)
  }

  private func validateSchema(_ model: Value) throws {
    guard let url = Bundle.module.url(forResource: "compose-spec", withExtension: "json") else {
      throw ComposeError("Compose schema missing from the installation")
    }
    let schema = try Schema(instance: String(contentsOf: url, encoding: .utf8))
    let result = try schema.validate(instance: model.json())
    guard !result.isValid else { return }
    func deepest(_ issue: JSONSchema.ValidationError) -> JSONSchema.ValidationError {
      let children = (issue.errors ?? []).map(deepest)
      return children.max {
        $0.instanceLocation.description.count < $1.instanceLocation.description.count
      } ?? issue
    }
    let failures = (result.errors ?? []).map(deepest)
    if let issue = failures.max(by: {
      $0.instanceLocation.description.count < $1.instanceLocation.description.count
    }) {
      let reason =
        issue.message.isEmpty
        ? "property or value is not allowed by the Compose schema" : issue.message
      throw ComposeError("invalid Compose file at \(issue.instanceLocation): \(reason)")
    }
    throw ComposeError("invalid Compose file")
  }
}
