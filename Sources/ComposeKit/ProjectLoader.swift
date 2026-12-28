import Foundation

struct ProjectLoader {
  struct LocalEnvironment: Sendable {
    let explicitDirectory: URL?
    let workingDirectory: URL
    let commandDefaults: [String: String]
    let values: [String: String]
    let usesDefaultFile: Bool
    let inputFiles: Set<URL>
  }

  let options: Options
  let environment: [String: String]
  let directory: URL

  init(
    options: Options, environment: [String: String] = ProcessInfo.processInfo.environment,
    directory: URL? = nil
  ) {
    self.options = options
    if let directory {
      self.directory = directory.absoluteURL.standardized
    } else {
      let physical = URL.currentDirectory()
      if let path = environment["PWD"], path.hasPrefix("/"),
        URL(fileURLWithPath: path).resolvingSymlinksInPath() == physical.resolvingSymlinksInPath()
      {
        self.directory = URL(fileURLWithPath: path, isDirectory: true).standardized
      } else {
        self.directory = physical
      }
    }
    var environment = environment
    if environment["PWD"] == nil { environment["PWD"] = self.directory.path }
    self.environment = environment
  }

  func localEnvironment() throws -> LocalEnvironment {
    func invocationPath(_ path: String) -> URL {
      URL(fileURLWithPath: absolutePath(path, relativeTo: directory, home: nil))
    }
    let explicitDirectory = options.value("project-directory").flatMap { path in
      path.isEmpty ? nil : invocationPath(path)
    }
    let files = options.values("file")
    let fileDirectory =
      files.first(where: { $0 != "-" && !$0.isEmpty }).map {
        Self.remote($0) ? directory : invocationPath($0).deletingLastPathComponent()
      } ?? directory
    let working = explicitDirectory ?? fileDirectory
    let commandDirectory =
      options.value("legacy-workdir")?.isEmpty == false ? fileDirectory : working
    var envFiles = options.values("env-file")
    if envFiles.isEmpty {
      envFiles = environment["COMPOSE_ENV_FILES"]?.split(separator: ",").map(String.init) ?? []
    }
    let automatic = try envFiles.isEmpty && !Self.disablesDefaultEnvironment(environment)
    let commandFiles = envFiles.map(invocationPath)
    let remote = files.contains(where: Self.remote)
    var inputFiles = Set<URL>()
    let defaults =
      try remote
      ? environment
      : loadEnvironment(
        commandFiles, defaultDirectory: automatic ? commandDirectory : nil, base: environment,
        recordInput: { inputFiles.insert($0) })
    let useDefault = try automatic && !Self.disablesDefaultEnvironment(defaults)
    let projectFiles = envFiles.map {
      URL(fileURLWithPath: absolutePath($0, relativeTo: directory, home: environment["HOME"]))
    }
    let values: [String: String]
    if !remote, useDefault == automatic, working == commandDirectory, projectFiles == commandFiles {
      values = defaults
    } else {
      let base = environment.merging(defaults.filter { $0.key.hasPrefix("COMPOSE_") }) { host, _ in
        host
      }
      values = try loadEnvironment(
        projectFiles, defaultDirectory: useDefault ? working : nil, base: base,
        recordInput: { inputFiles.insert($0) })
    }
    return LocalEnvironment(
      explicitDirectory: explicitDirectory, workingDirectory: working, commandDefaults: defaults,
      values: values,
      usesDefaultFile: useDefault, inputFiles: inputFiles)
  }

  private static func disablesDefaultEnvironment(_ values: [String: String]) throws -> Bool {
    guard let value = values["COMPOSE_DISABLE_ENV_FILE"] else { return false }
    guard let disabled = parseComposeBoolean(value) else {
      throw ComposeError("COMPOSE_DISABLE_ENV_FILE must be a boolean", code: 2)
    }
    return disabled
  }

  func load(
    targets: [String] = [], publication: PublishSources? = nil
  ) async throws -> Project {
    try await loadServiceSelection(targets: targets, publication: publication).project
  }

  func loadServiceSelection(
    targets: [String], publication: PublishSources? = nil
  ) async throws -> (project: Project, targets: [String]) {
    let local = try options.localEnvironment ?? localEnvironment()
    guard options.usesProjectModelOrInventory else {
      return try await loadProject(targets: targets, publication: publication, local: local)
    }

    let flagName = options.value("project-name").flatMap { $0.isEmpty ? nil : $0 }
    let fallbackName =
      flagName ?? local.commandDefaults["COMPOSE_PROJECT_NAME"].flatMap { $0.isEmpty ? nil : $0 }
    let flagFile = !options.values("file").isEmpty
    let explicitFile = flagFile || local.commandDefaults["COMPOSE_FILE"]?.isEmpty == false
    func fallback(_ name: String) -> (project: Project, targets: [String]) {
      (labelProject(name, directory: local.workingDirectory, environment: local.values), targets)
    }
    if let flagName, !explicitFile { return fallback(flagName) }

    let waits = options.command == "wait"
    do {
      let loaded = try await loadProject(
        targets: waits ? [] : targets, publication: publication, local: local)
      if waits && !loaded.project.files.isEmpty { try loaded.project.validateServiceNames(targets) }
      return waits ? (loaded.project, targets) : loaded
    } catch let error as Project.ServiceSelectionError {
      guard case .missing = error, !waits, options.command != "restart",
        !Task.isCancelled, let fallbackName,
        flagName == nil || !flagFile
      else { throw error }
      return fallback(fallbackName)
    } catch {
      guard let fallbackName, !explicitFile, !Task.isCancelled, !(error is CancellationError)
      else { throw error }
      let message =
        "compose file found but could not be loaded (\(error.localizedDescription)), "
        + "falling back to label-based mode for project \(String(reflecting: fallbackName))"
      AppleCLI(options: options).progressWarning(message, resource: .compose, text: message)
      return fallback(fallbackName)
    }
  }

  private func labelProject(
    _ name: String, directory: URL, environment: [String: String]
  ) -> Project {
    let literal = ["logs", "stats", "volumes", "wait"].contains(options.command)
    let name = literal ? name : name.lowercased()
    return Project(
      name: name, directory: directory, files: [],
      model: ["name": .string(name), "services": [:]], environment: environment)
  }

  private func loadProject(
    targets: [String], publication: PublishSources?, local: LocalEnvironment
  ) async throws -> (project: Project, targets: [String]) {
    var options = self.options
    if options.command == "config" && options.has("compatibility") {
      options.flags["no-normalize"] = []
    }
    let working = local.workingDirectory
    var env = local.values
    var inputFiles = local.inputFiles
    let explicitName = options.value("project-name").flatMap { $0.isEmpty ? nil : $0 }
    let requestedName =
      explicitName ?? env["COMPOSE_PROJECT_NAME"].flatMap { $0.isEmpty ? nil : $0 }
    let inventoryOnly = options.usesProjectNameForOperations && requestedName != nil
    if let explicitName, !inventoryOnly || options.command == "exec" {
      try checkName(explicitName)
    }
    let selectedFiles =
      inventoryOnly && !(options.command == "exec" && local.usesDefaultFile)
      ? [] : try findFiles(in: working, environment: env, validating: !inventoryOnly)
    let projectDirectory =
      local.explicitDirectory ?? selectedFiles.first(where: { $0 != "-" }).map {
        Self.remote($0) ? working : URL(fileURLWithPath: $0).deletingLastPathComponent()
      } ?? working
    if local.usesDefaultFile && projectDirectory.standardized.path != working.path {
      env = try loadEnvironment(
        [], defaultDirectory: projectDirectory, base: env, recordInput: { inputFiles.insert($0) })
    }
    if inventoryOnly || (selectedFiles.isEmpty && options.usesProjectModelOrInventory),
      let projectName = requestedName
    {
      return (labelProject(projectName, directory: working, environment: env), targets)
    }
    guard !selectedFiles.isEmpty else {
      throw ComposeError("no configuration file provided: not found")
    }
    var git = GitProject(options: options, environment: env)
    let gitFiles = try selectedFiles.map { try GitProject.accepts($0) ? git.load($0).file : $0 }
    var oci = OCIProject(options: options, environment: env)
    let files = try await oci.resolve(gitFiles)
    let pathBase =
      local.explicitDirectory ?? files.first(where: {
        oci.origins[$0] != nil || git.origins[$0] != nil
      }).map {
        URL(fileURLWithPath: $0).deletingLastPathComponent()
      } ?? projectDirectory
    var reader = ProjectDocuments(options: options, git: git, oci: oci)
    let documents = try reader.read(files)
    if options.configListing == .variables {
      var raw = try await reader.resolve(
        documents, files: files, directory: pathBase, environment: env, ancestors: [])
      raw = .object(raw.object.filter { $0.key != "name" })
      return (Project(name: "", directory: pathBase, files: files, model: raw), [])
    }
    let name: String
    if let explicitName {
      name = explicitName
    } else if let explicit = env["COMPOSE_PROJECT_NAME"], !explicit.isEmpty {
      try checkName(explicit)
      name = explicit
    } else {
      var interpolation = Interpolation(environment: env, cli: AppleCLI(options: options))
      let declared = documents.compactMap { document -> String? in
        switch document.value["name"] {
        case .overrideValue(let name), .reset(let name):
          return name.string ?? (name.isNull ? "null" : nil)
        case let name:
          return name.string
        }
      }.last { !$0.isEmpty }
      let raw =
        try declared.map {
          options.has("no-interpolate") ? $0 : try interpolation.expandString($0)
        } ?? projectDirectory.lastPathComponent
      let normalized = raw.lowercased().filter {
        $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
      }
      name = String(normalized.drop(while: { $0 == "-" || $0 == "_" }))
      try checkName(name)
    }
    env["COMPOSE_PROJECT_NAME"] = name
    try await publication?.stage(files, directory: pathBase, environment: env, reader: &reader)
    var model = try await reader.resolve(
      documents, files: files, directory: pathBase, environment: env, ancestors: [])
    publication?.groups = reader.publicationGroups
    var fields = model.object
    fields["version"] = nil
    if !options.rendersUninterpolatedModel || !options.has("no-normalize") {
      fields["name"] = .string(name)
    }
    model = .object(fields)
    var project = Project(
      name: name, directory: pathBase, files: files, model: model,
      remoteFiles: reader.oci.origins.merging(reader.git.origins) { original, _ in original },
      environment: env,
      resourceValues: reader.resourceValues, inputFiles: inputFiles.union(reader.inputFiles),
      relayImage: local.commandDefaults["COMPOSE_RELAY_IMAGE"])
    if options.has("compatibility") || composeEnvironmentFlag(env["COMPOSE_COMPATIBILITY"]) {
      project.separator = "_"
    }
    if options.command == "config" && options.rendersUninterpolatedModel {
      try reader.resolveServiceEnvironments(in: &project)
      try project.resolveResources(options: options)
      if !targets.isEmpty && options.configListing == nil {
        let message =
          "service filtering is not applied when --no-interpolate is set, the full model will be rendered"
        AppleCLI(options: options).progressWarning(message, resource: .compose, text: message)
      }
      return (project, [])
    }
    let targets = options.listsUnfilteredProject ? [] : targets
    if !options.has("no-consistency") { try project.validateDeclarations() }
    let scoped =
      !targets.isEmpty
      && ["config", "build", "watch", "up", "create", "scale", "run", "pull", "push"].contains(
        options.command)
    let existingSelection = options.changesExistingContainers && !targets.isEmpty
    let inventorySelection =
      !targets.isEmpty && ["ps", "logs", "events", "volumes"].contains(options.command)
    let checkConsistency = !options.has("no-consistency")
    if (existingSelection || inventorySelection) && checkConsistency {
      var initiallyActive = project
      try initiallyActive.selectProfiles(options: options, exactTargets: [])
      try initiallyActive.resolveResources(options: options)
      try initiallyActive.validateConsistency(including: nil)
    }
    var activeTargets = targets
    let buildContexts =
      options.command == "build" ? project.buildContextDependencies(for: targets).sorted() : []
    let configured = try project.selectProfiles(
      options: options, exactTargets: activeTargets + buildContexts,
      activateJobProfiles: !existingSelection && !inventorySelection)
    if options.command == "run", let target = targets.first {
      try reader.selectJob(target, in: &project)
    }
    if options.acceptsServicePatterns {
      activeTargets = try project.selectServices(activeTargets)
      options.arguments = activeTargets
    }
    if existingSelection || inventorySelection {
      let selected = try project.selectServices(activeTargets)
      let closure = Set(
        try project.order(
          selected, checkConsistency: checkConsistency && !inventorySelection,
          selectingServices: inventorySelection))
      let retained = options.command == "down" ? configured.union(closure) : closure
      let services = project.services
      for (name, service) in services where !retained.contains(name) {
        project.disabledServices[name] = service
      }
      project.model["services"] = .object(services.filter { retained.contains($0.key) })
    }
    let selected =
      try scoped
      ? Set(project.order(activeTargets + buildContexts, checkConsistency: checkConsistency)) : []
    let checked =
      try scoped && checkConsistency
      ? Set(project.order(configured.union(selected).sorted(), dependencies: .required)) : nil
    try project.resolveResources(options: options, validating: inventorySelection ? [] : checked)
    if checkConsistency && !inventorySelection {
      try project.validateConsistency(including: checked)
    }
    if scoped && options.command == "config" {
      project.model["services"] = .object(project.services.filter { selected.contains($0.key) })
      try project.resolveResources(options: options)
    }
    if scoped || !["config", "alpha viz"].contains(options.command) {
      project.removeUnavailableOptionalDependencies()
    }
    switch options.command {
    case "build":
      project.dockerBuildDefaultServices = configured
    case "run" where options.has("no-deps"):
      project.dockerBuildDefaultServices = Set(activeTargets)
    case "up", "create", "run", "watch":
      project.dockerBuildDefaultServices = scoped ? selected : Set(project.services.keys)
    default:
      break
    }
    if let platform = project.environment["DOCKER_DEFAULT_PLATFORM"], !platform.isEmpty,
      let services = project.dockerBuildDefaultServices
    {
      for name in services.sorted() {
        guard let service = project.services[name], service["platform"].string?.isEmpty != false
        else { continue }
        let platforms = service["build"]["platforms"].strings
        if !platforms.isEmpty && !platforms.contains(platform) {
          throw ComposeError(
            "service \(name) build.platforms does not include DOCKER_DEFAULT_PLATFORM=\(platform)")
        }
      }
    }
    if !options.configHashSelectors.isEmpty {
      let keys = Set(try project.selectServices(options.configHashSelectors))
      project.model["services"] = .object(project.services.filter { keys.contains($0.key) })
    }
    let scope: ProjectDocuments.EnvironmentScope
    switch options.command {
    case "up", "create", "scale", "run", "watch", "push":
      scope =
        activeTargets.isEmpty
        ? .all : .selected(options.has("no-deps") ? Set(activeTargets) : selected)
    case "start", "restart":
      scope = .existingStart
    case "pull" where scoped:
      project.model["services"] = .object(project.services.filter { selected.contains($0.key) })
      scope = .provider
    case "down", "stop", "pull":
      scope = .provider
    case "config" where options.listsUnfilteredProject && options.configListing != .hash:
      scope = .withoutFiles
    case "build" where scoped:
      var initiallyActive = project
      initiallyActive.model["services"] = .object(
        project.services.filter { configured.contains($0.key) })
      try reader.resolveServiceEnvironments(in: &initiallyActive, scope: .withoutFiles)
      return (project, activeTargets)
    case "build", "ps", "rm", "kill", "logs", "images", "volumes", "exec", "cp", "port",
      "top", "stats", "wait", "events", "export", "commit", "attach", "pause", "unpause":
      scope = .withoutFiles
    default:
      scope = .all
    }
    try reader.resolveServiceEnvironments(in: &project, scope: scope)
    return (project, activeTargets)
  }

  private static func remote(_ path: String) -> Bool {
    OCIProject.accepts(path) || GitProject.accepts(path)
  }

  private func checkName(_ name: String) throws {
    guard name.wholeMatch(of: #/[a-z0-9][a-z0-9_-]*/#) != nil else {
      throw ComposeError(
        "invalid project name \(String(reflecting: name)). Use lowercase letters, digits, hyphens and underscores and start with a letter or digit"
      )
    }
  }

  private func findFiles(in working: URL, environment: [String: String], validating: Bool) throws
    -> [String]
  {
    var files = options.values("file")
    let filesFromEnvironment = files.isEmpty && environment["COMPOSE_FILE"] != nil
    if filesFromEnvironment, let path = environment["COMPOSE_FILE"] {
      let separator = environment["COMPOSE_PATH_SEPARATOR"].flatMap { $0.isEmpty ? nil : $0 } ?? ":"
      files =
        separator == ":" && Self.remote(path)
        ? [path] : path.components(separatedBy: separator)
    }
    if !files.isEmpty {
      guard !validating || files.filter({ $0 == "-" }).count <= 1 else {
        throw ComposeError("stdin can only be read once")
      }
      return try files.compactMap {
        guard !$0.isEmpty else {
          if !validating { return nil }
          throw ComposeError(
            filesFromEnvironment
              ? "empty Compose file path in COMPOSE_FILE" : "empty Compose file path"
          )
        }
        guard $0 != "-", !Self.remote($0) else { return $0 }
        let path = absolutePath($0, relativeTo: directory, home: nil)
        if validating && filesFromEnvironment {
          try validateComposeFile(
            path, selectedAs: "\(String(reflecting: $0)) set by COMPOSE_FILE environment variable")
        }
        return path
      }
    }
    var current = working
    while true {
      func first(_ names: [String]) -> String? {
        let matches = names.map { current.appendingPathComponent($0).path }.filter {
          FileManager.default.fileExists(atPath: $0)
        }
        if matches.count > 1 {
          AppleCLI(options: options).progressWarning(
            "Multiple Compose files found. Using \(matches[0])", resource: .compose,
            text:
              "Multiple Compose files found. Using \(URL(fileURLWithPath: matches[0]).lastPathComponent)"
          )
        }
        return matches.first
      }
      if let main = first([
        "compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml",
      ]) {
        let override = first([
          "compose.override.yml", "compose.override.yaml", "docker-compose.override.yml",
          "docker-compose.override.yaml",
        ])
        let discovered = [main] + (override.map { [$0] } ?? [])
        if validating {
          for path in discovered {
            try validateComposeFile(
              path, selectedAs: "\(String(reflecting: path)) found by default file discovery")
          }
        }
        return discovered
      }
      let parent = current.deletingLastPathComponent().standardized
      guard parent.path != current.path else { return [] }
      current = parent
    }
  }

  private func validateComposeFile(_ path: String, selectedAs selection: String) throws {
    do {
      let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      let properties = try file.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
      if properties.isDirectory == true {
        throw ComposeError("\(path) is a directory")
      }
      guard properties.isRegularFile == true else {
        throw ComposeError("\(path) is not a regular file")
      }
    } catch {
      throw ComposeError("compose file \(selection) is invalid: \(error.localizedDescription)")
    }
  }
}

func loadEnvironment(
  _ explicit: [URL], defaultDirectory: URL?, base: [String: String],
  recordInput: (URL) -> Void = { _ in }
) throws -> [String: String] {
  var urls = explicit
  if let defaultDirectory {
    let path = defaultDirectory.appendingPathComponent(".env")
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    {
      urls.append(path)
    }
  }
  var entries: [String: String] = [:]
  for url in urls {
    let values = try DotEnv.load(
      url, environment: base, previous: entries, kind: "env file", recordInput: recordInput)
    entries.merge(values) { _, later in later }
  }
  return base.merging(entries) { existing, _ in existing }
}

extension Options {
  var changesExistingContainers: Bool {
    switch command {
    case "down", "stop", "rm", "kill", "pause", "unpause": true
    default: false
    }
  }

  var usesProjectModelOrInventory: Bool {
    switch command {
    case "ps", "logs", "events", "wait", "volumes", "start", "restart": true
    default: changesExistingContainers
    }
  }

}
