import ContainerizationError
import ContainerizationOCI
import Darwin
import Foundation

public enum Compose {
  static let version = "0.1.0"

  public static func run(_ arguments: [String]) async -> Int32 {
    var options = Options(command: "")
    func reportError(_ message: String) {
      options.progressMode.reportError(message)
    }
    do {
      if let name = arguments.first, let action = NativeCommand(rawValue: name) {
        return try await action.perform(Array(arguments.dropFirst()))
      }
      if arguments.first == "__resize_attachment" {
        try await AttachmentTerminal.resize(Array(arguments.dropFirst()))
        return 0
      }
      if arguments.first == "__supervise" || arguments.first == "__observe_start" {
        return try ServiceSupervisor.run(arguments)
      }
      if arguments.first == "__detached_run" {
        return try OneOffSupervisor.run(arguments)
      }
      if arguments.first == "__schedule" {
        return try JobSupervisor.run(arguments)
      }
      if arguments.first == "__provider_relay" {
        return ProviderRelayRuntime.run(arguments)
      }
      try options.parseArguments(arguments)
      if options.has("help") {
        print(try CommandSpec.help(options.command))
        return 0
      }
      try options.validateArgumentCount()
      if options.command == "version" {
        if options.has("short") {
          print(version)
        } else if options.value("format") == "json" {
          print(try Value.object(["version": .string(version)]).json())
        } else {
          print("Apple Container Compose version \(version)")
        }
      } else {
        try options.applyLegacyProjectOptions()
        if options.has("dry-run") {
          options.dryRunSourceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("compose-preview-" + UUID().uuidString, isDirectory: true)
        }
        defer {
          if let directory = options.dryRunSourceDirectory {
            try? FileManager.default.removeItem(at: directory)
          }
        }
        let projectLoader = ProjectLoader(options: options)
        let localEnvironment = try projectLoader.localEnvironment()
        options.localEnvironment = localEnvironment
        try options.loadEnvironmentControls(
          localEnvironment.commandDefaults, progress: projectLoader.environment["COMPOSE_PROGRESS"])
        if options.command.isEmpty {
          print(try CommandSpec.help(""))
          return 0
        }
        let diagnosticCLI = AppleCLI(
          dryRun: options.has("dry-run"), progress: options.progressMode)
        for warning in options.legacyWarnings {
          diagnosticCLI.progressWarning(warning, resource: .compose, text: warning)
        }
        if options.has("verbose") {
          diagnosticCLI.trace(
            "Starting compose \(options.command) with parallel limit \(options.parallelLimit)")
        }
        try options.validateCommandOptions()
        if options.command == "publish" {
          try await Publisher(options: options).run()
        } else {
          try await execute(&options)
        }
      }
      return 0
    } catch let error as ComposeError {
      if options.showUsage, let help = try? CommandSpec.help(options.command) { print(help) }
      reportError(error.description)
      return error.code
    } catch RegistryClient.Error.invalidStatus(let url, let status, _) {
      let endpoint = url.prefix { $0 != "?" }
      reportError(
        "registry request to \(endpoint) failed with HTTP \(status.code) \(status.reasonPhrase)")
      return 1
    } catch let error as ContainerizationError {
      reportError(error.message)
      return 1
    } catch {
      reportError(
        (error as? LocalizedError)?.errorDescription ?? String(describing: error))
      return 1
    }
  }

  private static func execute(_ options: inout Options) async throws {
    switch options.command {
    case "alpha generate":
      try await AlphaGenerate.run(options)
      return
    case "alpha viz":
      try await AlphaViz.run(options)
      return
    default:
      break
    }
    if options.configListing == .variables {
      try await ConfigVariables.render(options)
      return
    }
    let cli = AppleCLI(options: options, tracksTerminalProgress: true)
    defer { cli.finishProgress() }
    if options.command.hasPrefix("bridge ") {
      try await Bridge(options: options, cli: cli).run()
      return
    }
    if options.command == "ls" || (options.command == "stats" && options.has("all-projects")) {
      let project = Project(name: "", directory: .currentDirectory(), files: [], model: [:])
      try Engine(project: project, options: options, cli: cli).operate()
      return
    }
    let loaded = try await ProjectLoader(options: options).loadServiceSelection(
      targets: options.serviceTargets)
    var project = loaded.project
    if options.command == "wait" {
      if cli.dryRun { throw ComposeError("wait is not supported in dry-run mode") }
      try cli.withInterruptibleCommands { observer in
        if project.files.isEmpty && options.has("down-project") {
          project = try inventoryProject(project, options: options, inventory: observer.inventory())
        }
        try Engine(project: project, options: options, cli: observer).operate()
      }
      return
    }
    if options.acceptsServicePatterns { options.arguments = loaded.targets }
    if project.files.isEmpty && !options.usesProjectNameForOperations {
      project = try inventoryProject(project, options: options, inventory: cli.inventory())
      if ["start", "restart"].contains(options.command) {
        options.arguments = try project.selectServices(loaded.targets)
      }
    } else if ["start", "watch"].contains(options.command), !loaded.targets.isEmpty {
      options.arguments = try project.order(loaded.targets)
    }
    if ["start", "restart"].contains(options.command), !project.files.isEmpty,
      project.services.isEmpty
    {
      _ = try cli.inventory()
      return
    }
    let engine = Engine(project: project, options: options, cli: cli)
    if options.command == "watch" {
      try engine.watch()
      return
    }
    switch options.command {
    case "config": try await engine.renderConfig()
    case "build", "pull", "push": try await engine.manageImages()
    case "events": try engine.events()
    case "up", "create", "scale", "start", "stop", "restart", "run", "down", "rm", "kill",
      "pause", "unpause":
      try engine.validateLifecycle()
      try engine.session.acquire(project.name, dryRun: cli.dryRun)
      defer { engine.session.release() }
      let attached =
        !options.has("detach")
        && (options.command == "run" || (options.command == "up" && !options.has("no-start")))
      if attached {
        try engine.lifecycle()
      } else {
        try engine.withInterruptibleHooks { try $0.lifecycle() }
      }
      if !["run", "pause", "unpause"].contains(options.command) { try engine.refreshHosts() }
    default: try engine.operate()
    }
  }

  private static func inventoryProject(
    _ project: Project, options: Options, inventory: [ContainerRecord]
  ) -> Project {
    let recoversDependencies =
      ["start", "restart", "stop", "down"].contains(options.command)
      || (options.command == "rm" && options.has("stop"))
    let targeted = options.changesExistingContainers && !options.arguments.isEmpty
    let includesOneOff = targeted && options.command == "kill" && options.removesOrphans
    var services: Object = [:]
    for item in inventory where item.isWorkload(in: project.name) {
      if item.oneOff && (!includesOneOff || item.scheduled) { continue }
      guard let service = item.service else { continue }
      if recoversDependencies, services[service] != nil { continue }
      var config: Value = ["image": .string(item.image)]
      if recoversDependencies, let label = item.labels[Label.dependencies], !label.isEmpty {
        config["depends_on"] = .object(
          inventoryDependencies(label, required: options.command == "start"))
      }
      services[service] = config
    }
    var project = project
    project.model["services"] = .object(services)
    return project
  }

  private static func inventoryDependencies(_ label: String, required: Bool) -> Object {
    let serviceName = #/[a-zA-Z0-9._-]+/#
    var dependencies: Object = [:]
    for entry in label.split(separator: ",") {
      let fields = entry.split(separator: ":", omittingEmptySubsequences: false)
      guard fields.count <= 3, let name = fields.first, name.wholeMatch(of: serviceName) != nil
      else { continue }
      let condition = fields.count > 1 ? String(fields[1]) : "running_or_healthy"
      let restart = fields.count > 2 ? parseComposeBoolean(String(fields[2])) ?? false : true
      dependencies[String(name)] = [
        "condition": .string(condition), "restart": .bool(restart), "required": .bool(required),
      ]
    }
    return dependencies
  }
}

extension Options {
  var removesOrphans: Bool {
    has("remove-orphans") || (!has("remove-orphans=false") && removeOrphansByDefault)
  }

  var serviceTargets: [String] {
    if usesProjectNameForOperations { return [] }
    switch command {
    case "run": return Array(arguments.prefix(1))
    case "scale": return scaleReplicas.keys.sorted()
    default: return arguments
    }
  }

  var acceptsServicePatterns: Bool {
    switch command {
    case "build", "config", "create", "pull", "push", "restart", "start", "up", "watch": true
    default: false
    }
  }
}
