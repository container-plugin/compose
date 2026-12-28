import Darwin
import Foundation

extension Options {
  var registersJobs: Bool { command == "up" || command == "create" }
}

extension Project {
  var scheduledJobNames: [String] {
    model["jobs"].object.filter { !$0.value["triggers"]["schedule"].array.isEmpty }.keys.sorted()
  }

  var scheduledWorkloadNames: Set<String> {
    Set(scheduledJobNames.flatMap { scheduleWorkloads(for: $0) })
  }

  func scheduleWorkloads(for root: String) -> [String] {
    var names: Set<String> = []
    var pending = [root]
    let jobs = model["jobs"].object
    while let name = pending.popLast(), let job = jobs[name] {
      guard names.insert(name).inserted else { continue }
      pending += job["depends_on"].object.keys.filter {
        jobs[$0] != nil && jobs[$0]?["triggers"]["schedule"].array.isEmpty == true
      }
    }
    return names.sorted()
  }

  func jobForManualRun(_ name: String) throws -> Value {
    let job = model["jobs"][name]
    guard job["triggers"]["manual"].bool != false else {
      throw ComposeError("job \(name) sets manual: false and cannot be triggered by run")
    }
    return .object(job.object.filter { $0.key != "triggers" })
  }

  var jobDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/Application Support/container-compose/jobs", isDirectory: true
      )
      .appendingPathComponent(digest(name), isDirectory: true)
  }

  func registrationFile(_ job: String) -> URL {
    jobDirectory.appendingPathComponent(digest(job) + ".json")
  }

  func jobResultFile(_ job: String) -> URL {
    jobDirectory.appendingPathComponent(digest(job) + ".result")
  }

  func jobQueueFile(_ job: String) -> URL {
    jobDirectory.appendingPathComponent(digest(job) + ".queue")
  }

  func jobCleanupFile(_ job: String) -> URL {
    jobDirectory.appendingPathComponent(digest(job) + ".cleanup")
  }

  func registrations() throws -> [JobRegistration] {
    let urls: [URL]
    do {
      urls = try FileManager.default.contentsOfDirectory(
        at: jobDirectory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    } catch CocoaError.fileReadNoSuchFile { return [] }
    return try urls.filter { $0.pathExtension == "json" }.map { url in
      let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard info.isRegularFile == true, info.isSymbolicLink != true else {
        throw ComposeError("invalid job registration file")
      }
      let job = try JSONDecoder().decode(JobRegistration.self, from: Data(contentsOf: url))
      guard registrationFile(job.name).lastPathComponent == url.lastPathComponent else {
        throw ComposeError("job registration does not match its name")
      }
      return job
    }.sorted { $0.name < $1.name }
  }
}

struct JobRegistration: Codable {
  let name: String
  let hash: String
  let token: UUID
  let generation: UUID?
  let previous: Int

  var identity: UUID { generation ?? token }

  func active(in project: Project) throws -> Bool {
    let fd = open(project.registrationFile(name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ComposeError("cannot open schedule for \(name)") }
    defer { close(fd) }
    if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
    guard errno == EWOULDBLOCK else { throw ComposeError("cannot lock schedule for \(name)") }
    return true
  }

  func cancel(in project: Project, cli: AppleCLI) throws {
    try cli.report(.cancelSchedule, .job(name)) {
      if cli.dryRun {
        if !cli.progressMode.replacesNativeOutput {
          warn("[dry-run] remove schedule for job \(name)")
        }
        return
      }
      let cleanup = Engine(project: project, options: Options(command: "__schedule"), cli: cli)
      try cleanup.drainJobVolumes(project.jobCleanupFile(name))
      try FileManager.default.removeItem(at: project.registrationFile(name))
      for file in [project.jobResultFile(name), project.jobQueueFile(name)] {
        do {
          try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {}
      }
      _ = rmdir(project.jobDirectory.path)
    }
  }
}

struct ScheduledJobResult: Codable {
  let registration: UUID
  var outcome: JobOutcome?
  var active: Attempt?
  var exits: [String: [Completion]]?

  struct Attempt: Codable, Equatable {
    let container: String
    let start: String?

    init?(_ record: ContainerRecord, in project: Project) {
      guard record.scheduled, record.project == project.name,
        let runID = record.labels[Label.runID], !runID.isEmpty,
        let created = record.raw["configuration"]["creationDate"].string
      else { return nil }
      container = digest(
        [
          record.id, runID, created, record.configHash ?? "", record.imageDigest ?? "",
          record.labels[Label.scheduleOwner] ?? "", record.service ?? "",
        ].joined(separator: "\0"))
      start = project.exitIdentity(for: record)
    }

    func matches(_ record: ContainerRecord, in project: Project) -> Bool {
      guard let current = Self(record, in: project), current.container == container else {
        return false
      }
      return start == nil || current.start == nil || current.start == start
    }
  }

  struct Completion: Codable {
    let attempt: Attempt
    let code: Int32
  }

  static func read(_ name: String, in project: Project, registration: UUID) throws -> Self? {
    do {
      let data = try Data(contentsOf: project.jobResultFile(name))
      let result = try JSONDecoder().decode(Self.self, from: data)
      return result.registration == registration ? result : nil
    } catch CocoaError.fileReadNoSuchFile { return nil }
  }
}

extension Project {
  func scheduledExit(
    for record: ContainerRecord, attempt: ScheduledJobResult.Attempt
  ) -> Int32? {
    guard record.scheduled, record.project == name, let service = record.service else { return nil }
    let owner = record.labels[Label.scheduleOwner] ?? service
    guard let data = try? Data(contentsOf: registrationFile(owner)),
      let registration = try? JSONDecoder().decode(JobRegistration.self, from: data),
      registration.name == owner,
      let result = try? ScheduledJobResult.read(
        owner, in: self, registration: registration.identity),
      let exit = result.exits?[service]?.last(where: { $0.attempt == attempt }),
      (0...255).contains(exit.code)
    else { return nil }
    return exit.code
  }
}

struct JobOutcome: Codable {
  let started: Bool
  let code: Int?

  static let unavailable = Self(started: false, code: nil)
}

// The private pipe carries resolved values. Only the registration identity goes to disk.
struct JobDefinition: Codable {
  let name: String
  let projectName: String
  let directory: URL
  let files: [String]
  let separator: String
  let model: Value
  let schedules: [Value]
  let values: [String: [String: String]]
  let platform: String?
  let appleDefaultPlatform: String?
  let modelRunnerEndpoint: ModelEndpoint?
  let prerequisites: [String]?
  let scheduledDependencies: [String: Value]?
  let shortenedNetworkNames: [String: String]?
  let shortenedVolumeNames: [String: String]?

  init(_ name: String, workloads: [String], in project: Project) throws {
    self.name = name
    projectName = project.name
    directory = project.directory
    files = project.configFiles
    separator = project.separator
    platform = project.environment["DOCKER_DEFAULT_PLATFORM"]
    appleDefaultPlatform = project.appleDefaultPlatform
    modelRunnerEndpoint = project.modelRunnerEndpoint
    schedules = project.model["jobs"][name]["triggers"]["schedule"].array
    for schedule in schedules { _ = try JobSchedule(schedule) }
    let local = Set(workloads)
    var dependencies: [String: Value] = [:]
    for workload in workloads {
      let config = project.model["services"][workload]
      guard config["image"].string != nil || !config["build"].isNull else {
        throw ComposeError("scheduled workload \(workload) needs an image or a build context")
      }
      for dependency in config["depends_on"].object.keys where !local.contains(dependency) {
        let peer = project.model["jobs"][dependency]
        if !peer["triggers"]["schedule"].array.isEmpty {
          dependencies[dependency] = ["triggers": peer["triggers"]]
        }
      }
    }
    prerequisites = workloads.count > 1 ? workloads.filter { $0 != name } : nil
    scheduledDependencies = dependencies.isEmpty ? nil : dependencies
    var peers: Object = [:]
    let networkKeys = project.resourceKeys("networks", for: workloads, includingInit: false)
    for (key, peer) in project.services where !local.contains(key) {
      let networks = peer["networks"].object.filter { networkKeys.contains($0.key) }
      if !networks.isEmpty { peers[key] = ["networks": .object(networks)] }
    }
    for workload in workloads {
      peers[workload] = .object(
        project.model["services"][workload].object.filter { $0.key != "build" })
    }
    var snapshot: Value = ["services": .object(peers)]
    var resolved: [String: [String: String]] = [:]
    for kind in ["networks", "volumes", "configs", "secrets", "models"] {
      for key in project.resourceKeys(kind, for: workloads) {
        snapshot[kind][key] = project.model[kind][key]
        if let value = project.resourceValue(kind, key) {
          resolved[kind, default: [:]][key] = value
        }
      }
    }
    model = snapshot
    values = resolved
    let shortened = project.shortenedNetworkNames.filter { !snapshot["networks"][$0.key].isNull }
    shortenedNetworkNames = shortened.isEmpty ? nil : shortened
    let shortenedVolumes = project.shortenedVolumeNames.filter {
      !snapshot["volumes"][$0.key].isNull
    }
    shortenedVolumeNames = shortenedVolumes.isEmpty ? nil : shortenedVolumes
  }

  func engine() -> Engine {
    var project = Project(name: projectName, directory: directory, files: files, model: model)
    project.resourceValues = values
    project.separator = separator
    project.shortenedNetworkNames = shortenedNetworkNames ?? [:]
    project.shortenedVolumeNames = shortenedVolumeNames ?? [:]
    project.environment["DOCKER_DEFAULT_PLATFORM"] = platform
    project.environment["CONTAINER_DEFAULT_PLATFORM"] = appleDefaultPlatform
    project.modelRunnerEndpoint = modelRunnerEndpoint
    let options = Options(command: "__schedule", flags: ["volumes": []])
    return Engine(project: project, options: options, cli: AppleCLI())
  }

  func containerID(for workload: String) -> String {
    Self.containerID(
      project: projectName, job: workload, separator: separator,
      owner: workload == name ? nil : name)
  }

  static func containerID(project: String, job: String, separator: String, owner: String? = nil)
    -> String
  {
    let prefix = [project, job, "job"].joined(separator: separator)
    let identity = owner.map { [project, $0, job].joined(separator: "\0") } ?? project + "." + job
    return String(prefix.prefix(50)) + separator + digest(identity).prefix(12)
  }
}

struct JobPlan {
  private let context: Engine
  private let bindDirectories: [String]
  private let recoveryNetworks: Set<String>
  private let workloads: [String]
  private let registration: JobRegistration
  private let data: Data
  private let active: Bool

  init(
    _ name: String, engine: Engine, inventory: [ContainerRecord],
    exportedMounts: [String: [InheritedVolume]], existing: JobRegistration?
  ) throws {
    var project = engine.project
    let selected = Set(project.scheduleWorkloads(for: name))
    var graph = project
    for (job, config) in project.model["jobs"].object {
      graph.model["services"][job] = .object(config.object.filter { $0.key != "triggers" })
    }
    workloads = try graph.order([name]).filter { selected.contains($0) }
    for workload in workloads {
      project.model["services"][workload] =
        workload == name ? graph.model["services"][name] : try project.jobForManualRun(workload)
    }
    context = Engine(project: project, options: engine.options, cli: engine.cli)
    let models = try context.resolvingModels(for: context.modelWorkloads(workloads), prepare: false)
    let definition = try JobDefinition(name, workloads: workloads, in: models.project)
    let scheduler = definition.engine()
    var directories: [String] = []
    var networks: Set<String> = []
    for workload in workloads {
      let id = definition.containerID(for: workload)
      if let current = inventory.first(where: { $0.id == id }),
        !current.scheduled || current.project != project.name || current.service != workload
          || (current.labels[Label.scheduleOwner] ?? current.service) != name
      {
        throw ComposeError("scheduled job container name \(id) is already in use")
      }
      try Healthcheck(definition.model["services"][workload]["healthcheck"])?.validate()
      var portPlan = PortPlan()
      try portPlan.add(service: workload, name: id, in: scheduler)
      let publications = try portPlan.bindings(allocating: false)[id] ?? []
      let launch = try scheduler.containerLaunch(
        service: workload, index: 1, name: id, oneOff: true, publications: publications,
        inventory: inventory, exportedMounts: exportedMounts
      )
      directories += launch.bindDirectories
      if let hosts = launch.hosts { networks.formUnion(hosts.networks.keys) }
    }
    bindDirectories = directories
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    data = try encoder.encode(definition)
    let hash = digest(String(decoding: data, as: UTF8.self))
    active = try existing?.active(in: project) == true
    if let existing, existing.hash != hash {
      throw ComposeError("scheduled job \(name) has changed. Run down before registering it again")
    }
    if active && existing?.generation == nil
      && project.scheduledWorkloadNames.contains(where: {
        let rule = project.model["jobs"][$0]["depends_on"][name]
        return !rule.isNull && rule["required"].bool != false
          && rule["condition"] != "service_healthy"
      })
    {
      throw ComposeError(
        "schedule for prerequisite \(name) predates job result tracking. Run down before registering it again"
      )
    }
    let now = Int(Date.now.timeIntervalSince1970 / 60)
    var previous = now
    if !active && existing != nil {
      recoveryNetworks = networks
      let properties = try project.registrationFile(name).resourceValues(forKeys: [
        .contentModificationDateKey
      ])
      if let modified = properties.contentModificationDate {
        previous = max(0, min(now, Int(modified.timeIntervalSince1970 / 60)))
      }
    } else {
      recoveryNetworks = []
    }
    registration = JobRegistration(
      name: name, hash: hash, token: UUID(), generation: existing?.identity ?? UUID(),
      previous: previous)
  }

  func register() throws {
    let name = registration.name
    _ = try context.prepareImages(workloads)
    _ = try context.resolvingModels(for: context.modelWorkloads(workloads))
    try context.ensureResources(for: workloads)
    try context.ensureBindDirectories(bindDirectories, service: name)
    guard context.cli.dryRun || !active else { return }
    try context.cli.report(.schedule, .job(name)) { try installSchedule(name) }
  }

  private func installSchedule(_ name: String) throws {
    let cli = context.cli
    if cli.dryRun {
      if !cli.progressMode.replacesNativeOutput { warn("[dry-run] schedule job \(name)") }
      return
    }
    let project = context.project
    let path = project.registrationFile(name)
    let child = try Compose.worker(["__schedule", registration.token.uuidString])
    let environment = ProcessInfo.processInfo.environment
    child.environment?["DOCKER_CONFIG"] = DockerBuildProxy.configuredDirectory(in: environment)
    for key in ["DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS", "DOCKER_TLS_VERIFY"] {
      child.environment?[key] = environment[key]
    }
    let input = Pipe()
    let ready = Pipe()
    child.standardInput = input
    child.standardOutput = ready
    try RuntimeFile(
      location: path, contents: JSONEncoder().encode(registration), mode: 0o600
    ).install(modificationTime: registration.previous * 60)
    do {
      try child.run()
      try input.fileHandleForWriting.write(contentsOf: data)
      try input.fileHandleForWriting.close()
      guard ready.fileHandleForReading.readData(ofLength: 1) == Data([1]) else {
        throw ComposeError("could not start schedule for job \(name)")
      }
    } catch {
      try? input.fileHandleForWriting.close()
      try? registration.cancel(in: project, cli: AppleCLI())
      throw error
    }
    project.notifyHostChanges(on: recoveryNetworks)
    if !cli.progressMode.replacesNativeOutput { warn("Scheduled job \(name)") }
  }
}
