import Foundation
import Synchronization

private struct ReplicaTarget {
  let name: String
  let index: Int
  let existing: ContainerRecord?

  var id: String { existing?.id ?? name }
}

private struct ServiceTarget {
  let name: String
  let hash: String
  let recreate: Bool
  let completes: Bool
  let replicas: [ReplicaTarget]
}

private struct Replica: Sendable {
  let id: String
  let index: Int
  let launch: ContainerLaunch
  let existing: ContainerRecord?

  var portsChanged: Bool {
    guard let existing else { return false }
    let previous = LaunchResources(existing).ports
    return Set(previous.map(\.normalized)) != Set(launch.resources.ports.map(\.normalized))
  }
}

private struct ServiceConvergence: Sendable {
  let name: String
  let hash: String
  let replicas: [Replica]
  let recreate: Bool

  func starting(replacing: Set<String>, restarting: Set<String>) -> [Replica] {
    replicas.filter {
      $0.existing?.running != true || replacing.contains($0.id) || restarting.contains($0.id)
    }
  }

  func replacements(image: String?, platform: ImagePlatform?, mountedImages: [ImageTarget: String])
    -> [String]
  {
    replicas.compactMap { replica in
      guard let record = replica.existing else { return nil }
      let changed = record.configHash != hash || (image != nil && record.imageDigest != image)
      let platformChanged =
        if let platform, let actual = record.imagePlatform {
          actual != platform
        } else { false }
      let inherited = record.labels[VolumeSource.hashLabel] != replica.launch.volumeInheritanceHash
      let mount = replica.launch.imageMountFingerprint(mountedImages)
      let imageMountChanged = mount != nil && record.labels[ImageMount.digestLabel] != mount
      return recreate || changed || platformChanged || inherited || imageMountChanged
        || replica.portsChanged
        || replica.launch.fileSnapshotChanged
        || !replica.launch.newAnonymousVolumes.isEmpty ? record.id : nil
    }
  }
}

private struct ConvergenceRequest {
  struct Run {
    let service: String
    let name: String
    let command: [String]
  }

  let order: [String]
  let requested: [String]
  let overrides: [String: Int]
  let inventory: [ContainerRecord]
  let start: Bool
  var run: Run?
}

private struct ConvergencePlan {
  let request: ConvergenceRequest
  let services: [ServiceConvergence]
  let providers: [String: ProviderService]
  let removals: [ContainerRecord]
  let run: ContainerLaunch?
}

extension LaunchResources {
  func conflictsWhileRunning(with other: Self) -> Bool {
    volumes.contains { name, access in
      guard let otherAccess = other.volumes[name] else { return false }
      return access == .writable || otherAccess == .writable
    } || ports.contains { port in other.ports.contains(where: port.conflicts) }
  }
}

extension Engine {
  func lifecycle(foregroundStop: ForegroundStop? = nil) throws {
    let requested = options.arguments
    let dependencies = !options.has("no-deps")
    switch options.command {
    case "up":
      let start = !options.has("no-start")
      let wait = options.has("wait")
      let timeout = options.seconds("wait-timeout") ?? 0
      let selected = try convergenceOrder(requested, dependencies: dependencies)
      if let exitCode = options.value("exit-code-from") {
        guard selected.contains(exitCode) else {
          throw ComposeError("service \(exitCode) was not selected for up")
        }
        guard !project.hasProvider(exitCode) else {
          throw ComposeError("--exit-code-from requires a container service")
        }
      }
      let foreground = start && !options.has("detach") && !selected.isEmpty
      let attached = foreground ? try attachSelection(requested, selected: selected) : []
      let watching = start && options.has("watch")
      let previewForeground = foreground && cli.dryRun && !wait
      let watchPlan =
        watching ? try watchPlan(project.order(requested, dependencies: .none)) : nil
      if foreground && !cli.dryRun {
        session.liveLogServices.withLock { $0 = Set(attached) }
        try runForeground(attached, selected: selected, watchPlan: watchPlan) { enroll in
          try converge(requested, start: true, dependencies: dependencies, beforeStart: enroll)
          if wait {
            try waitUntilReady(selected.filter { !project.hasProvider($0) }, timeout: timeout)
          }
        }
        return
      }
      try converge(requested, start: start && !previewForeground, dependencies: dependencies)
      if cli.dryRun, let watchPlan { previewWatch(watchPlan) }
      if previewForeground {
        print("end of 'compose up' output, interactive run is not supported in dry-run mode")
      }
      if start && !cli.dryRun && wait {
        try waitUntilReady(selected.filter { !project.hasProvider($0) }, timeout: timeout)
      }
    case "create":
      try converge(requested, start: false, dependencies: dependencies)
    case "scale":
      let overrides = options.scaleReplicas
      try converge(
        overrides.keys.sorted(), start: true, dependencies: dependencies, overrides: overrides)
    case "run":
      try runOneOff()
    case "start", "stop", "restart", "kill", "rm", "down", "pause", "unpause":
      try changeExisting(requested, foregroundStop: foregroundStop)
    default:
      throw ComposeError("unknown lifecycle command: \(options.command)")
    }
  }

  func converge(
    _ requested: [String], start: Bool, dependencies: Bool = true, beforeStart: () -> Void = {}
  ) throws {
    try converge(
      requested, start: start, dependencies: dependencies,
      overrides: options.parseScaleOverrides(options.values("scale")), beforeStart: beforeStart)
  }

  private func converge(
    _ requested: [String], start: Bool, dependencies: Bool, overrides: [String: Int],
    beforeStart: () -> Void = {}
  ) throws {
    let ordered = try convergenceOrder(requested, dependencies: dependencies)
    if !overrides.isEmpty {
      let loaded = Set(try dependencies ? ordered : project.order(requested))
      if let service = overrides.keys.sorted().first(where: { !loaded.contains($0) }) {
        throw ComposeError("no such service: \(service)")
      }
    }
    if options.registersJobs {
      for workload in project.scheduledWorkloadNames.sorted() {
        _ = try LogPolicy(project.model["jobs"][workload], project: project, service: workload)
      }
    }
    let inventory = try cli.inventory()
    let active = ordered.filter {
      project.hasProvider($0) || replicaCount($0, overrides: overrides) > 0
    }
    let engine = try resolvingModels(for: modelWorkloads(active))
    let request = ConvergenceRequest(
      order: ordered, requested: requested, overrides: overrides, inventory: inventory, start: start
    )
    let plan = try engine.convergencePlan(request)
    let registrations = try options.registersJobs ? project.registrations() : []
    let names = options.registersJobs ? project.scheduledJobNames : []
    let exportedMounts = Dictionary(
      uniqueKeysWithValues: plan.services.compactMap { service -> (String, [InheritedVolume])? in
        guard let primary = service.replicas.first,
          primary.existing == nil || !options.has("no-recreate")
        else { return nil }
        return (service.name, primary.launch.volumeExports)
      })
    let removed = Set(plan.removals.map(\.id))
    let jobInventory = inventory.filter { !removed.contains($0.id) }
    let jobs = try names.map { name in
      try JobPlan(
        name, engine: self, inventory: jobInventory, exportedMounts: exportedMounts,
        existing: registrations.first { $0.name == name })
    }
    if let service = options.watchPruneService {
      try engine.withWatchImagePrune(service) {
        try engine.apply(plan, beforeStart: beforeStart)
      }
    } else {
      try engine.apply(plan, beforeStart: beforeStart)
    }
    for job in jobs { try job.register() }
    guard options.registersJobs else { return }
    let byOwner = Dictionary(
      grouping: inventory.filter { $0.project == project.name && $0.scheduled }
    ) { $0.labels[Label.scheduleOwner] ?? $0.service ?? "" }
    let registered = Dictionary(uniqueKeysWithValues: registrations.map { ($0.name, $0) })
    let owners = Set(registered.keys).union(byOwner.keys)
    for name in owners.sorted() where !names.contains(name) && !project.disabledJobs.contains(name)
    {
      if removesOrphans || project.model["jobs"].object[name] != nil {
        let runs = byOwner[name] ?? []
        let stops = try stopPlans(runs)
        let volumes = try anonymousVolumes(
          removing: runs, inventory: inventory, orphanedJobRuns: true)
        try registered[name]?.cancel(in: project, cli: cli)
        for run in runs { try removeContainer(run, stop: stops[run.id]) }
        try removeAnonymousVolumes(volumes)
      } else if !ignoresOrphans, let registration = registered[name] {
        cli.progressWarning(
          "orphan job \(registration.name) is still scheduled. Use --remove-orphans to cancel it",
          resource: .job(registration.name), text: "Orphan job is still scheduled")
      }
    }
  }

  private func convergenceOrder(_ requested: [String], dependencies: Bool) throws -> [String] {
    if dependencies || requested.isEmpty { return try project.order(requested) }
    let explicit = Set(try project.order(requested, dependencies: .none))
    var selection = project
    let services = project.services.filter { explicit.contains($0.key) }.mapValues { config in
      var service = config
      service["depends_on"] = .object(
        config["depends_on"].object.filter { explicit.contains($0.key) })
      return service
    }
    selection.model["services"] = .object(services)
    return try selection.order(requested)
  }

  private func isOrphan(_ record: ContainerRecord) -> Bool {
    guard let service = record.service, !record.scheduled else { return false }
    if record.oneOff { return ["exited", "dead"].contains(record.operationState) }
    return project.services[service] == nil && project.disabledServices[service] == nil
  }

  private func convergencePlan(
    _ request: ConvergenceRequest, imageDefaults: [String: ImageLaunchDefaults] = [:]
  ) throws -> ConvergencePlan {
    let ordered = request.order
    let inventory = request.inventory
    let overrides = request.overrides
    let requested = request.requested
    let byID = try containerIndex(inventory)
    let owned = inventory.filter { $0.isWorkload(in: project.name) }
    let byService = Dictionary(grouping: owned.filter { !$0.oneOff }) { $0.service ?? "" }
    let explicit = Set(requested.isEmpty ? ordered : requested)
    var providers: [String: ProviderService] = [:]
    for service in ordered {
      if let provider = try project.provider(service) { providers[service] = provider }
    }
    let noRecreate = options.has("no-recreate")
    let renew = options.has("renew-anon-volumes")
    let inheritsVolumes = ordered.contains { service in
      guard providers[service] == nil, byService[service] != nil else { return false }
      return imageDefaults[service]?.volumes.isEmpty == false
        || project.model["services"][service]["volumes"].array.contains {
          $0["type"] == "volume" && $0["source"].isNull
        }
    }
    let anonymous =
      try inheritsVolumes ? Set(cli.resources("volume").filter(isAnonymous).map(\.id)) : []
    let volumeSources = Set(ordered.filter { replicaCount($0, overrides: overrides) > 0 })
    let selected = convergenceStartVisits(request) + (request.run.map { [$0.service] } ?? [])
    var exportedMounts: [String: [InheritedVolume]] = [:]
    let orphans = owned.filter(isOrphan).sorted { $0.id < $1.id }
    let removing = removesOrphans ? orphans : []
    var plannedIDs = Set<String>()
    var removalGroups: [[ContainerRecord]] = []
    var targets: [ServiceTarget] = []
    for service in ordered {
      if providers[service] != nil {
        removalGroups.append((byService[service] ?? []).reversed().filter { !$0.providerRelay })
        continue
      }
      let config = project.model["services"][service]
      let count = replicaCount(service, overrides: overrides)
      guard count >= 0 else {
        throw ComposeError("replica count for \(service) must be non-negative")
      }
      if count > 1 && !config["container_name"].isNull {
        throw ComposeError(
          "cannot scale \(service) above one replica because it sets container_name")
      }
      if count > 1
        && config["ports"].array.contains(where: {
          guard let published = $0["published"].string else { return false }
          return published != "0" && !published.contains("-")
        })
      {
        throw ComposeError(
          "cannot scale \(service) above one replica while it uses fixed published host ports")
      }
      let observed = (byService[service] ?? []).sorted { ($0.index, $0.id) < ($1.index, $1.id) }
      let observedByNumber = Dictionary(grouping: observed, by: \.index)
      var retained = Set<String>()
      let replicas = try (0..<count).map { offset in
        let index = offset + 1
        let name = project.containerName(service, index: index)
        var existing = byID[name]
        if noRecreate && existing == nil {
          existing = observedByNumber[index]?.first
        }
        if let existing {
          guard existing.isWorkload(in: project.name), existing.service == service,
            !existing.oneOff,
            existing.index == index
          else {
            throw ComposeError("container name \(name) is already in use by another container")
          }
          retained.insert(existing.id)
        }
        let id = existing?.id ?? name
        guard plannedIDs.insert(id).inserted else {
          throw ComposeError("more than one replica would use container name \(id)")
        }
        return ReplicaTarget(name: name, index: index, existing: existing)
      }
      let recreate =
        explicit.contains(service)
        ? options.has("force-recreate") || renew : options.has("always-recreate-deps")
      targets.append(
        ServiceTarget(
          name: service, hash: try project.serviceHash(service), recreate: recreate,
          completes: request.start && completionRule(for: service, selected: selected) != nil,
          replicas: replicas))
      removalGroups.append(observed.reversed().filter { !retained.contains($0.id) })
    }
    let removals = removalGroups.reversed().flatMap { $0 } + removing
    var reservations = LaunchReservations(inventory, removing: removals)
    let released = reservations.releasePorts(for: plannedIDs)
    var portPlan = PortPlan(
      reserved: reservations.ports,
      reclaimable: released.union(removals.filter(\.running).flatMap { LaunchResources($0).ports }),
      starting: request.start)
    for service in targets {
      for target in service.replicas {
        if let current = target.existing, current.running,
          noRecreate || (!service.recreate && current.configHash == service.hash)
        {
          portPlan.retainRunningPorts(of: current)
        }
        if noRecreate, let existing = target.existing {
          portPlan.keep(existing, completes: service.completes)
        } else {
          try portPlan.add(
            service: service.name, name: target.name, in: self, existing: target.existing,
            completes: service.completes)
        }
      }
    }
    if let run = request.run {
      try portPlan.add(service: run.service, name: run.name, in: self, oneOff: true)
    }
    let publications = try portPlan.bindings()
    let services = try targets.map { group in
      let service = group.name
      let replicas = try group.replicas.map { target in
        let name = target.name
        let index = target.index
        let existing = target.existing
        let id = target.id
        let launch = try containerLaunch(
          service: service, index: index, name: name, publications: publications[name] ?? [],
          existing: existing, anonymousVolumes: anonymous, volumeSources: volumeSources,
          inventory: inventory, exportedMounts: exportedMounts,
          renewAnonymous: renew && (group.recreate || existing?.configHash != group.hash),
          imageDefaults: imageDefaults[service] ?? ImageLaunchDefaults())
        if index == 1 { exportedMounts[service] = launch.volumeExports }
        let usage =
          noRecreate ? existing.map(LaunchResources.init) ?? launch.resources : launch.resources
        if request.start {
          try reservations.reserve(usage, for: id, completesBeforeNext: group.completes)
        } else {
          try reservations.reserveCreated(usage, for: id)
        }
        return Replica(
          id: id, index: index, launch: launch, existing: existing)
      }
      return ServiceConvergence(
        name: service, hash: group.hash, replicas: replicas, recreate: group.recreate)
    }

    for service in services {
      try validateInitSteps(for: service.name, plannedVolumes: exportedMounts)
    }

    let run = try request.run.map { run in
      guard !plannedIDs.contains(run.name) else {
        throw ComposeError(
          "one-off container name \(run.name) conflicts with a dependency container")
      }
      let launch = try containerLaunch(
        service: run.service, index: 1, name: run.name, oneOff: true,
        command: run.command.isEmpty ? nil : run.command,
        publications: publications[run.name] ?? [],
        volumeSources: Set(services.filter { !$0.replicas.isEmpty }.map(\.name)),
        inventory: inventory, exportedMounts: exportedMounts,
        imageDefaults: imageDefaults[run.service] ?? ImageLaunchDefaults())
      try reservations.reserve(launch.resources, for: run.name, completesBeforeNext: false)
      return launch
    }
    if imageDefaults.isEmpty && !orphans.isEmpty && !removesOrphans && !ignoresOrphans {
      cli.progressWarning(
        "found orphan containers: \(orphans.map(\.id).joined(separator: ", ")); use --remove-orphans to remove them",
        resource: .compose, text: "Found orphan containers")
    }
    try validateVolumeRenewal(
      services.flatMap(\.replicas), removing: removals, inventory: inventory)
    return ConvergencePlan(
      request: request, services: services, providers: providers, removals: removals, run: run)
  }

  private func validateVolumeRenewal(
    _ replicas: [Replica], removing: [ContainerRecord], inventory: [ContainerRecord]
  ) throws {
    let replaced = Set(replicas.flatMap { $0.launch.replacedAnonymousVolumes })
    guard !replaced.isEmpty else { return }
    let reconciled = Set(replicas.map(\.id) + removing.map(\.id))
    var attachments = replicas.map { ($0.id, $0.launch.resources) }
    attachments += inventory.filter { !reconciled.contains($0.id) }.map {
      ($0.id, LaunchResources($0))
    }
    for (id, resources) in attachments {
      if let volume = replaced.intersection(resources.volumes.keys).min() {
        throw ComposeError(
          "cannot renew anonymous volume \(volume) while container \(id) would keep using it")
      }
    }
  }

  private func replicaCount(_ service: String, overrides: [String: Int]) -> Int {
    let config = project.model["services"][service]
    return overrides[service] ?? config["scale"].int ?? config["deploy"]["replicas"].int ?? 1
  }

  private func convergenceStartVisits(_ request: ConvergenceRequest) -> [String] {
    request.order.filter { name in
      if project.hasProvider(name) { return true }
      let deploy = project.model["services"][name]["deploy"]
      return deploy.isNull || (request.overrides[name] ?? deploy["replicas"].int) != 0
    }
  }

  @discardableResult
  private func apply(_ preview: ConvergencePlan, beforeStart: () -> Void = {}) throws -> (
    providers: [String: ProvisionedProvider], run: ContainerLaunch?
  ) {
    let request = preview.request
    let start = request.start
    let overrides = request.overrides
    let providers = request.order.compactMap { preview.providers[$0] }
    let client = providerClient
    let state = ProviderState(project: project)
    var registrations = !cli.dryRun && !providers.isEmpty ? try state.registrations() : [:]
    var executables: [String: String] = [:]
    for provider in providers {
      if let id = try client.identity(provider) {
        try registrations[provider.name]?.verify(provider, origin: state.origin, executable: id)
        executables[provider.name] = id
      }
    }
    let active = preview.services.filter { !$0.replicas.isEmpty }.map(\.name)
    let prepared = active + (request.run.map { [$0.service] } ?? [])
    let stoppable =
      preview.removals + preview.services.flatMap { $0.replicas.compactMap(\.existing) }
    let stops = try stopPlans(stoppable)
    let providerImages = ProviderBuildImages(providers)
    defer { providerImages.release(using: cli) }
    let imagePreparation = try prepareImages(prepared, providers: providerImages)
    try cli.watchCancellation?.check()
    let images = imagePreparation.digests
    let plan =
      try imagePreparation.defaults.isEmpty
      ? preview : convergencePlan(request, imageDefaults: imagePreparation.defaults)
    let mountedImages = try mountedImageManifests(
      plan.services.flatMap(\.replicas)
        .filter { !options.has("no-recreate") || $0.existing == nil }
        .flatMap { $0.launch.imageMounts }, prepared: imagePreparation.manifests)
    try pullProviderImages(
      providers, explicit: false, builtImages: imagePreparation.builtImages,
      executables: executables, stagedImages: providerImages.staged)
    var replacing: Set<String> =
      options.has("no-recreate")
      ? []
      : Set(
        plan.services.flatMap {
          $0.replacements(
            image: images[$0.name], platform: imagePreparation.platforms[$0.name],
            mountedImages: mountedImages)
        })
    let removed = Set(plan.removals.map(\.id))
    let eligible = Set(stoppable.map(\.id))
    let includeUnusedResources =
      ["up", "create"].contains(options.command) && options.has("all-resources")
    let resources = try planResources(
      for: prepared, inventory: request.inventory, eligible: eligible,
      replacing: options.has("force-recreate") ? replacing.union(removed) : removed,
      includingUnused: includeUnusedResources)
    try session.checkForegroundStartup()
    let removedForResources = resources.consumers.subtracting(removed)
    replacing.formUnion(removedForResources)
    session.foregroundRetirements.withLock { $0.formUnion(replacing.union(removed)) }
    var launches: [String: ContainerLaunch] = [:]
    for service in plan.services {
      for replica in service.replicas
      where replica.existing == nil || replacing.contains(replica.id) {
        launches[replica.id] = try replica.launch.resolvingEntrypoint(in: self)
      }
    }
    try resources.createMissing()
    try validateNetworkReplacements(resources)
    for service in plan.services {
      if let first = service.replicas.first {
        try ensureBindDirectories(first.launch.bindDirectories, service: service.name)
      }
    }
    try cli.watchCancellation?.check()
    let newVolumes = plan.services.flatMap(\.replicas).flatMap {
      launches[$0.id]?.newAnonymousVolumes ?? []
    }
    let createdVolumes = try createAnonymousVolumes(newVolumes)
    var applied = false
    defer {
      if applied {
        removeRenamedNetworks(resources)
      } else {
        discardUnusedAnonymousVolumes(createdVolumes)
      }
    }
    var updated = Set(
      plan.services.filter { service in
        service.replicas.contains { replacing.contains($0.id) }
      }.map(\.name))
    var restarting = Set<String>()
    var restartLocks: [ReplicaRestart] = []
    defer { withExtendedLifetime(restartLocks) {} }
    func stopForRestart(_ record: ContainerRecord) throws {
      try session.checkForegroundStartup()
      _ = session.foregroundRetirements.withLock { $0.insert(record.id) }
      if !cli.dryRun,
        let lock = try project.holdRestart(record.id)
      {
        restartLocks.append(lock)
      }
      try stopContainer(record, plan: stops[record.id])
      restarting.insert(record.id)
    }
    if !updated.isEmpty {
      for service in plan.services.reversed() {
        let edges = project.model["services"][service.name]["depends_on"].object
        guard
          edges.contains(where: { updated.contains($0.key) && $0.value["restart"].bool == true })
        else { continue }
        for replica in service.replicas.reversed() {
          guard let record = replica.existing, stops[record.id] != nil else { continue }
          try stopForRestart(record)
        }
      }
    }

    for record in plan.removals {
      try session.checkForegroundStartup()
      try removeContainer(record, stop: stops[record.id])
    }
    if !resources.replacements.isEmpty {
      for service in plan.services.reversed() {
        for replica in service.replicas.reversed() where removedForResources.contains(replica.id) {
          guard let record = replica.existing else { continue }
          if !restarting.contains(record.id) {
            try stopForRestart(record)
          }
          try session.checkForegroundStartup()
          try removeContainer(record, stop: nil)
        }
      }
      try replaceResources(resources)
    }
    var previousPorts = Set<HostPort>()
    var releaseBeforeStart = Set<String>()
    for replica in plan.services.flatMap(\.replicas) {
      let ports = replica.launch.resources.ports
      if replacing.contains(replica.id),
        replica.portsChanged
          || (start && ports.contains { previousPorts.contains(where: $0.conflicts) })
      {
        releaseBeforeStart.insert(replica.id)
      }
      previousPorts.formUnion(ports)
    }
    for service in plan.services.reversed() {
      for replica in service.replicas.reversed()
      where releaseBeforeStart.contains(replica.id) && !restarting.contains(replica.id) {
        guard let record = replica.existing, record.running else { continue }
        try stopForRestart(record)
      }
    }
    var results: [String: ProvisionedProvider] = [:]
    let services = Dictionary(uniqueKeysWithValues: plan.services.map { ($0.name, $0) })
    for name in request.order {
      let environment = try providerEnvironment(for: name, results: results)
      if let provider = plan.providers[name] {
        try session.checkForegroundStartup()
        var config = project.model["services"][name]
        if let count = overrides[name] {
          config["scale"] = .int(count)
          if !config["deploy"].isNull { config["deploy"]["replicas"] = .int(count) }
        }
        for (key, value) in try project.modelEnvironment(for: config).merging(
          environment.values, uniquingKeysWith: { _, provider in provider })
        {
          config["environment"][key] = .string(value)
        }
        if let result = try client.run(
          .up, service: provider, config: config, expectedExecutable: executables[name],
          beforeLaunch: {
            guard let executable = executables[name] else { return }
            let registration = state.registration(
              provider, config: config, executable: executable,
              permitsInventory: registrations[name]?.inventoryCleanup != false)
            if registrations.updateValue(registration, forKey: name) != registration {
              try state.save(registrations)
            }
          }
        ) {
          try reconcileProviderRelay(name, result: result)
          results[name] = ProvisionedProvider(position: results.count, result: result)
        }
        continue
      }
      guard let service = services[name] else { continue }
      let fingerprint = environment.fingerprint
      let dependencies = project.model["services"][name]["depends_on"].object
      if !options.has("no-recreate")
        && ((environment.observed && !cli.dryRun)
          || !dependencies.keys.contains(where: project.hasProvider))
      {
        for replica in service.replicas {
          guard let record = replica.existing,
            record.labels[ProviderEnvironment.label] != fingerprint
          else { continue }
          replacing.insert(record.id)
          _ = session.foregroundRetirements.withLock { $0.insert(record.id) }
          updated.insert(name)
        }
      }
      if dependencies.contains(where: {
        updated.contains($0.key) && $0.value["restart"].bool == true
      }) {
        for replica in service.replicas.reversed() {
          guard let record = replica.existing, stops[record.id] != nil,
            !replacing.contains(record.id), !restarting.contains(record.id)
          else { continue }
          try stopForRestart(record)
        }
      }
      try session.checkForegroundStartup()
      restartLocks += try createContainers(
        service, replacing: replacing, restarting: restarting, stops: stops,
        removedForResources: removedForResources, launches: launches,
        expectedDigest: images[name], mountedImages: mountedImages, environment: environment)
    }
    if start {
      let ordered = convergenceStartVisits(request)
      let selected = ordered + (request.run.map { [$0.service] } ?? [])
      var starting = Dictionary(
        uniqueKeysWithValues: ordered.map { name in
          let replicas =
            services[name]?.starting(replacing: replacing, restarting: restarting) ?? []
          return (name, replicas.map(\.id))
        })
      if let run = request.run { starting[run.service] = [] }
      let waits = DependencyWaits(engine: self, selected: Set(active), starting: starting)
      let claims = services.mapValues { service in
        service.replicas.map { replica in
          if let existing = replica.existing, !replacing.contains(replica.id) {
            return LaunchResources(existing)
          }
          return replica.launch.resources
        }
      }
      let serialized =
        watchesExitStatus
        || active.contains { !project.model["services"][$0]["pre_start"].array.isEmpty }
      beforeStart()
      try waits.start(ordered, resources: claims, serial: serialized) {
        [replacing, restarting] name in
        guard let service = services[name] else { return }
        try startContainers(
          service, replacing: replacing, restarting: restarting, waits: waits, selected: selected,
          parallelReplicas: active.count == 1 || serialized)
      }
    }
    applied = true
    return (results, plan.run)
  }

  private func createContainers(
    _ service: ServiceConvergence, replacing: Set<String>, restarting: Set<String>,
    stops: [String: ContainerStopPlan], removedForResources: Set<String>,
    launches: [String: ContainerLaunch], expectedDigest: String?,
    mountedImages: [ImageTarget: String], environment: ProviderEnvironment
  ) throws -> [ReplicaRestart] {
    try session.checkForegroundStartup()
    let fingerprint = environment.fingerprint
    let creating = service.replicas.filter { $0.existing == nil || replacing.contains($0.id) }
    let replacements = try creating.compactMap { replica -> ReplicaRestart? in
      guard !cli.dryRun, replica.existing != nil, !restarting.contains(replica.id) else {
        return nil
      }
      return try project.holdRestart(replica.id)
    }
    if !creating.isEmpty {
      for replica in creating {
        try cli.watchCancellation?.check()
        let launch = try launches[replica.id] ?? replica.launch.resolvingEntrypoint(in: self)
        var command = launch.command(using: cli, with: environment)
        if let fingerprint = launch.imageMountFingerprint(mountedImages) {
          command.arguments.insert(
            contentsOf: ["--label", "\(ImageMount.digestLabel)=\(fingerprint)"], at: 1)
        }
        let stagedImages = try stageImageMounts(
          launch.imageMounts, id: replica.id, images: mountedImages)
        defer { stagedImages?.discard() }
        if let record = replica.existing, !removedForResources.contains(record.id) {
          try removeContainer(
            record, stop: restarting.contains(record.id) ? nil : stops[record.id])
        }
        try installRuntimeFiles(launch, id: replica.id, stagedImages: stagedImages)
        do {
          try cli.run(command, .create, .container(replica.id))
        } catch {
          if (try? cli.boundedControl().inventory().contains(where: { $0.id == replica.id }))
            == false
          {
            discardRuntimeFiles(replica.id)
          }
          throw error
        }
      }

      let observed = cli.dryRun ? [:] : try containerIndex(cli.inventory())
      for replica in creating where !cli.dryRun {
        guard let record = observed[replica.id], record.isWorkload(in: project.name),
          record.service == service.name, !record.oneOff, record.index == replica.index,
          record.configHash == service.hash,
          record.labels[ProviderEnvironment.label] == fingerprint,
          record.labels[VolumeSource.hashLabel] == replica.launch.volumeInheritanceHash,
          record.labels[ImageMount.digestLabel]
            == replica.launch.imageMountFingerprint(mountedImages)
        else { throw ComposeError("could not verify creation of container \(replica.id)") }
        project.recordEvent("create", for: record)
        if let expectedDigest, record.imageDigest != expectedDigest {
          throw ComposeError(
            "image for container \(replica.id) changed during creation; retry \(options.command)")
        }
      }
    }
    return replacements
  }

  private func startContainers(
    _ service: ServiceConvergence, replacing: Set<String>, restarting: Set<String>,
    waits: DependencyWaits, selected: [String], parallelReplicas: Bool
  ) throws {
    guard !service.replicas.isEmpty else { return }
    for replica in service.replicas where !replacing.contains(replica.id) {
      if let record = replica.existing, record.running, !restarting.contains(replica.id),
        record.labels[Label.modelRelay] != nil
      {
        try prepareExistingHosts(record)
      }
    }
    let needsStart = service.starting(replacing: replacing, restarting: restarting)
    let previewReplicas =
      cli.dryRun
      ? service.replicas.compactMap { replacing.contains($0.id) ? nil : $0.existing } : nil
    try runInitSteps(
      for: service.name, starting: needsStart.map(\.id), previewReplicas: previewReplicas,
      check: waits.check)
    let replicaOrder = ParallelOrder(needsStart.count)
    let startReplica: @Sendable (Replica) throws -> Void = { replica in
      try waits.check()
      if !replacing.contains(replica.id), let existing = replica.existing {
        guard let observed = try currentContainer(existing),
          !observed.running || (cli.dryRun && restarting.contains(existing.id))
        else { return }
      }
      try startContainer(replica.id, service: service.name, selected: selected, check: waits.check)
    }
    if !parallelReplicas || watchesExitStatus
      || completionRule(for: service.name, selected: selected) != nil
    {
      try needsStart.forEach(startReplica)
    } else {
      _ = try parallelMap(needsStart, after: replicaOrder, perform: startReplica)
    }
  }

  private func runOneOff() throws {
    guard let service = options.arguments.first else {
      throw ComposeError("run needs a service name")
    }
    if options.runInput == .terminal && isatty(STDIN_FILENO) != 1 {
      throw ComposeError(
        "cannot attach stdin to a TTY-enabled container because stdin is not a terminal")
    }
    let selected = try project.order([service], dependencies: options.has("no-deps") ? .none : .all)
    guard !project.hasProvider(service) else {
      throw ComposeError("provider service \(service) cannot run a one-off container")
    }
    let config = project.model["services"][service]
    let logging = try LogPolicy(config, project: project, service: service)
    let dependencies = selected.filter { $0 != service }
    let inventory = try cli.inventory()
    let runID = UUID().uuidString.lowercased()
    let requestedName = options.value("name").flatMap { $0.isEmpty ? nil : $0 }
    let name = requestedName ?? project.oneOffName(service, runID: runID)
    if let occupied = inventory.first(where: { $0.id == name }),
      !removesOrphans || !occupied.isWorkload(in: project.name) || !isOrphan(occupied)
    {
      throw ComposeError("container name \(name) is already in use")
    }
    let active = dependencies.filter {
      project.hasProvider($0) || replicaCount($0, overrides: [:]) > 0
    }
    let workloads = modelWorkloads(active) + [project.model["services"][service]]
    let engine = try resolvingModels(for: workloads)
    let request = ConvergenceRequest(
      order: dependencies, requested: dependencies, overrides: [:], inventory: inventory,
      start: true,
      run: .init(service: service, name: name, command: Array(options.arguments.dropFirst())))
    let plan = try engine.convergencePlan(request)
    let result =
      try !options.has("detach") && !dependencies.isEmpty
      ? engine.withInterruptibleHooks { try $0.apply(plan) } : engine.apply(plan)
    guard let launch = result.run else { throw ComposeError("missing one-off container plan") }
    let environment = try engine.providerEnvironment(for: service, results: result.providers)
    var command = try launch.resolvingEntrypoint(in: self).command(using: cli, with: environment)
    try ensureBindDirectories(launch.bindDirectories, service: service)
    let createdVolumes = try createAnonymousVolumes(launch.newAnonymousVolumes)
    defer { discardUnusedAnonymousVolumes(createdVolumes) }
    let healthConfig = config["healthcheck"]
    if options.has("detach") {
      return try runDetached(
        launch, command: command, name: name, service: service, runID: runID,
        healthConfig: healthConfig, logging: logging)
    }
    command.arguments.insert(contentsOf: ["--label", "\(Label.runID)=\(runID)"], at: 1)
    let prepared = cli.dryRun ? nil : try command.prepare()
    defer { prepared?.close() }
    let attached = try prepared.map { try AttachedRun(cli.process($0.arguments)) }
    defer { attached?.close() }
    let remove = options.has("rm")
    var hostNetworks = Set((launch.hosts?.networks ?? [:]).keys)
    let publishesHosts = !hostNetworks.isEmpty
    try installRuntimeFiles(launch, id: name)
    let observesHealth = !Healthcheck.disabled(healthConfig)
    var runLease: FileHandle?
    defer {
      if remove, runLease != nil {
        finishAutoRemoval(
          id: name, service: service, runID: runID, owner: .attached(refreshHosts: publishesHosts))
      } else if !cli.dryRun,
        remove || (try? cli.inventory().contains(where: { $0.id == name })) == false
      {
        discardRuntimeFiles(name)
      }
      if let runLease {
        try? runLease.close()
        project.notifyHostChanges(on: hostNetworks)
      }
    }
    if !cli.dryRun {
      runLease = try project.claimAttachedRun(name, runID: runID)
    }
    session.release()
    guard let attached else {
      try cli.run(command, .create, .container(name))
      if project.model["jobs"][service].isNull {
        throw ComposeError("interactive run is not supported in dry-run mode")
      }
      return
    }
    do {
      let hasHooks = project.hasOneOffPostStartHooks(service)
      let mirrors = try launch.bindFileMirrors.map { try $0.observe() }
      defer { withExtendedLifetime(mirrors) {} }
      let child = attached.process
      let io = try cli.attachedIO(
        child, operation: command.arguments[0], terminal: options.runTerminal,
        interactive: options.runInput != .closed)
      defer { io.finish() }
      try attached.launch()
      try io.handoff(to: child)
      let monitoring = DispatchGroup()
      let stopMonitoring = Mutex(false)
      let record =
        observesHealth || hasHooks || publishesHosts
        ? observeRunStart(attached, id: name, service: service, runID: runID) : nil
      if observesHealth, let record {
        DispatchQueue.global().async(group: monitoring) {
          do {
            func active() -> Bool { !stopMonitoring.withLock { $0 } && child.isRunning }
            if let health = try startOneOffHealth(healthConfig, for: record, while: active) {
              try monitorOneOffHealth(health, for: record, while: active)
            }
          } catch {
            reportOneOffHealthError(error, id: name)
          }
        }
      }
      var hosts: HostsObservation?
      defer { hosts?.cancel() }
      let hooks = Result {
        try attached.checkInterruption()
        if publishesHosts, let record, record.running {
          hostNetworks.formUnion(record.hostChangeNetworks)
          project.notifyHostChanges(for: record)
          hosts = observeHosts(for: record) { child.isRunning }
          refreshHosts(afterChangeTo: name)
        }
        if hasHooks {
          try runOneOffPostStart(
            service: service, id: name, record: record, check: attached.checkInterruption)
        }
      }
      let wait = Result { try attached.wait {} }
      io.finish()
      stopMonitoring.withLock { $0 = true }
      monitoring.wait()
      defer { if publishesHosts && !remove { refreshHosts(afterChangeTo: name) } }
      try wait.get()
      let status = cli.terminationCode(child)
      if !remove, child.terminationReason == .exit,
        let finished = waitForFinishedStart(
          name, matching: { $0.oneOff && $0.service == service && $0.labels[Label.runID] == runID })
      {
        project.recordExit(status, for: finished)
        releaseFinishedModelRelay(finished)
      }
      if status == 0 { try hooks.get() }
      if status != 0 { throw ComposeError("", code: status) }
    }
  }

  func restartExisting(syncedReplicas: [String: [String: ContainerRecord]]) throws {
    try changeExisting(options.arguments, syncedReplicas: syncedReplicas)
  }

  private func changeExisting(
    _ requested: [String], recovered: [String: ProviderRegistration]? = nil,
    foregroundStop: ForegroundStop? = nil, syncedReplicas: [String: [String: ContainerRecord]] = [:]
  ) throws {
    let command = options.command
    let state = ProviderState(project: project)
    let inventoryDown = project.files.isEmpty && options.value("project-name") == project.name
    if command == "down", recovered == nil,
      inventoryDown || (!project.files.isEmpty && requested.isEmpty)
    {
      let registrations = try state.registrations()
      let missing = try inventoryDown ? registrations : removedProviders(registrations)
      if !missing.isEmpty {
        let definition = try recoverProviders(missing)
        try Engine(project: definition, options: options, cli: cli)
          .changeExisting(requested, recovered: registrations)
        return
      }
    }
    let waitTimeout = options.seconds("wait-timeout") ?? 0
    var requested = requested
    let signal = command == "kill" ? try lifecycleSignal(options.value("signal") ?? "KILL") : ""
    let targeted = options.changesExistingContainers && !requested.isEmpty
    if targeted && (command != "down" || project.files.isEmpty) {
      requested = requested.filter { project.services[$0] != nil }
      if requested.isEmpty {
        if command == "kill" { cli.information("No container to kill") }
        if command == "rm" { cli.information("No stopped containers") }
        return
      }
    }
    let order = try lifecycleSelection(requested)
    let selected = Set(order)
    let visits = order.filter {
      command != "start" || project.hasProvider($0)
        || project.model["services"][$0]["deploy"]["replicas"].int != 0
    }
    let providers =
      try ["stop", "down"].contains(command)
      ? order.compactMap { try project.provider($0) }
      : []
    let client = providerClient
    var registrations =
      try recovered ?? (!cli.dryRun && !providers.isEmpty ? state.registrations() : [:])
    var permitted: [String: ProviderService] = [:]
    var blocked: [String] = []
    for provider in providers {
      if inventoryDown, let recovered, recovered[provider.name]?.inventoryCleanup != true {
        blocked.append(provider.name)
        continue
      }
      if let id = try client.identity(provider) {
        try registrations[provider.name]?.verify(
          provider, origin: inventoryDown ? nil : state.origin, executable: id)
      }
      permitted[provider.name] = provider
    }
    let inventory = try cli.inventory()
    let projectDown = command == "down" && requested.isEmpty
    let includeOneOff = command == "kill" || (command == "down" && removesOrphans)
    let owned = inventory.filter {
      $0.isWorkload(in: project.name)
        && ($0.scheduled ? projectDown : includeOneOff || !$0.oneOff)
    }.sorted { ($0.service ?? "", $0.index, $0.id) < ($1.service ?? "", $1.index, $1.id) }
    let byService = Dictionary(grouping: owned) { $0.service ?? "" }
    let records =
      visits.flatMap { service in
        let candidates = byService[service] ?? []
        guard let synced = syncedReplicas[service] else { return candidates }
        return candidates.filter { synced[$0.id]?.isSameContainer(as: $0) == true }
      }
      + owned.filter {
        $0.scheduled && !selected.contains($0.service ?? "")
      }
    let reversed = Array(records.reversed())
    let orphans: [ContainerRecord]
    if command == "down" && removesOrphans {
      orphans = owned.filter { !selected.contains($0.service ?? "") && isOrphan($0) }
    } else if command == "kill" && removesOrphans && requested.isEmpty {
      orphans = owned.filter {
        guard let service = $0.service else { return false }
        return !$0.scheduled && !selected.contains(service)
          && project.disabledServices[service] == nil
      }
    } else {
      orphans = []
    }
    let requestedServices = Set(requested)
    let hooks =
      command == "down"
      ? inventory.filter {
        $0.project == project.name && $0.isPreStartHook
          && (projectDown || requestedServices.contains($0.service ?? ""))
      }.sorted { $0.id < $1.id } : []
    let stoppable = ["stop", "restart", "rm", "down"].contains(command) ? reversed + orphans : []
    let stops = try stopPlans(stoppable)
    switch command {
    case "pause", "unpause":
      try changePause(records.filter(\.running), pause: command == "pause")
    case "start", "restart":
      if command == "start", owned.isEmpty {
        if project.files.isEmpty {
          throw ComposeError("no container found for project \"\(project.name)\"")
        }
        if let service = visits.first(where: {
          !project.hasProvider($0) && replicaCount($0, overrides: [:]) > 0
        }) {
          throw ComposeError("service \"\(service)\" has no container to start")
        }
      }
      let starting = records.filter { !$0.providerRelay && (command == "restart" || !$0.running) }
      let engine = try checkModelEndpoints(starting)
      var reservations = LaunchReservations(inventory)
      for record in records where command == "restart" || !record.running {
        let completes = completionRule(for: record.service ?? "", selected: visits) != nil
        try reservations.reserve(
          LaunchResources(record), for: record.id, completesBeforeNext: completes)
      }
      let restartLocks =
        command == "restart" && !cli.dryRun
        ? try starting.compactMap { try project.holdRestart($0.id) } : []
      defer { withExtendedLifetime(restartLocks) {} }
      let candidates = records.filter { command == "restart" || !$0.running }
      try engine.startExisting(
        candidates, services: visits, restartStops: command == "restart" ? stops : nil)
      if options.has("wait") && !cli.dryRun {
        try waitUntilReady(order.filter { !project.hasProvider($0) }, timeout: waitTimeout)
      }
    case "stop":
      if permitted.isEmpty {
        try changeInReverseOrder(reversed) {
          try stopContainer($0, plan: stops[$0.id], foregroundStop: foregroundStop)
        }
        return
      }
      for service in order.reversed() {
        for record in (byService[service] ?? []).reversed() {
          try stopContainer(record, plan: stops[record.id], foregroundStop: foregroundStop)
        }
        if let provider = permitted[service] {
          _ = try client.run(
            .stop, service: provider, config: project.model["services"][service],
            expectedExecutable: registrations[service]?.executable)
        }
      }
    case "kill":
      let candidates = (reversed + orphans).filter(\.running)
      guard !candidates.isEmpty else {
        cli.information("No container to kill")
        return
      }
      try changeInReverseOrder(candidates) { record in
        guard try currentContainer(record)?.running == true else { return }
        try cli.run(["kill", "--signal", signal, "--", record.id], .kill, .container(record.id))
        if !cli.dryRun { project.recordEvent("kill", for: record, attributes: ["signal": signal]) }
      }
    case "rm":
      let candidates = reversed.filter { options.has("stop") || !$0.running }
      guard !candidates.isEmpty else {
        cli.information("No stopped containers")
        return
      }
      let volumes = try anonymousVolumes(removing: candidates, inventory: inventory)
      if !cli.dryRun && !options.has("force") {
        print("Remove \(candidates.map(\.id).joined(separator: ", "))? [y/N]")
        let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard answer == "y" || answer == "yes" else { return }
      }
      try changeInReverseOrder(candidates) { try removeContainer($0, stop: stops[$0.id]) }
      try removeAnonymousVolumes(volumes)
    case "down":
      let candidates = reversed + orphans + hooks
      let images = try imagesToRemove(selected: selected, includeOrphans: removesOrphans)
      let volumes = try anonymousVolumes(removing: reversed + hooks, inventory: inventory)
      if projectDown {
        for registration in try project.registrations() {
          try registration.cancel(in: project, cli: cli)
        }
      }
      for record in reversed where !selected.contains(record.service ?? "") {
        try removeContainer(record, stop: stops[record.id])
      }
      let relays = Set(
        order.filter {
          project.hasProvider($0) || (byService[$0] ?? []).contains(where: \.providerRelay)
        })
      if relays.isEmpty {
        let containers = reversed.filter { selected.contains($0.service ?? "") }
        try changeInReverseOrder(containers) { try removeContainer($0, stop: stops[$0.id]) }
      }
      for service in order.reversed() where !relays.isEmpty {
        for record in (byService[service] ?? []).reversed() {
          try removeContainer(record, stop: stops[record.id])
        }
        if let provider = permitted[service] {
          _ = try client.run(
            .down, service: provider, config: project.model["services"][service],
            expectedExecutable: registrations[service]?.executable)
        }
        if relays.contains(service) {
          try ProviderRelay(project: project, cli: cli, service: service).removeLink(
            removing: candidates)
        }
        if !cli.dryRun, permitted[service] != nil, registrations.removeValue(forKey: service) != nil
        {
          try state.save(registrations)
        }
      }
      for record in orphans { try removeContainer(record, stop: stops[record.id]) }
      for hook in hooks {
        do {
          try removeContainer(hook, stop: nil)
        } catch {
          cli.progressWarning(
            "could not remove retained pre_start container \(hook.id): \(error)",
            resource: .container(hook.id), text: "Could not remove retained pre_start container")
        }
      }
      if projectDown && project.files.isEmpty && options.value("project-name") == project.name {
        try ProviderRelay.removeUntrackedLinks(
          project: project, cli: cli, excluding: relays, removing: candidates)
      }
      try removeAnonymousVolumes(volumes)
      try removeResources(selected: selected, removing: candidates)
      try removeImages(images, removing: candidates)
      if !blocked.isEmpty {
        throw ComposeError(
          "provider teardown needs the original Compose definition for \(blocked.joined(separator: ", ")). Supply it with -f"
        )
      }
    default:
      break
    }
  }

  private func lifecycleSelection(_ requested: [String]) throws -> [String] {
    let command = options.command
    if command == "start" { return try project.order(requested) }
    let ordered = try project.order([])
    guard !requested.isEmpty else { return ordered }
    var selected = Set(try project.order(requested, dependencies: .none))
    if command == "down" || (command == "restart" && !options.has("no-deps")) {
      for service in ordered {
        let dependencies = project.model["services"][service]["depends_on"].object
        if dependencies.contains(where: { dependency, settings in
          selected.contains(dependency) && (command == "down" || settings["restart"].bool == true)
        }) {
          selected.insert(service)
        }
      }
    }
    return ordered.filter { selected.contains($0) }
  }

  private func startExisting(
    _ records: [ContainerRecord], services: [String], restartStops: [String: ContainerStopPlan]?
  ) throws {
    let restarting = restartStops != nil
    let selected = Set(
      services.filter { project.hasProvider($0) || replicaCount($0, overrides: [:]) > 0 })
    let byService = Dictionary(grouping: records) { $0.service ?? "" }
    let starting = Dictionary(
      uniqueKeysWithValues: services.map {
        ($0, byService[$0, default: []].map(\.id))
      })
    let waits = DependencyWaits(engine: self, selected: selected, starting: starting)
    let stopRecord: @Sendable (ContainerRecord) throws -> Void = { record in
      if let restartStops {
        try waits.check()
        try stopContainer(record, plan: restartStops[record.id])
      }
    }
    let startRecord: @Sendable (ContainerRecord) throws -> Void = { record in
      try waits.check()
      guard let service = record.service, let observed = try currentContainer(record),
        !observed.running || (cli.dryRun && restarting)
      else { return }
      if observed.providerRelay {
        try startExistingProviderRelay(observed)
      } else {
        try startContainer(
          record.id, service: service, selected: services, restarting: restarting ? observed : nil,
          check: waits.check)
      }
    }
    let changeRecord: @Sendable (ContainerRecord) throws -> Void = { record in
      try stopRecord(record)
      try startRecord(record)
    }
    let hasInit = records.contains {
      !$0.providerRelay && !project.model["services"][$0.service ?? ""]["pre_start"].array.isEmpty
    }
    if waits.hasConditions || hasInit || runsSerially || records.count < 2 {
      let resources = byService.mapValues { $0.map(LaunchResources.init) }
      try waits.start(services, resources: resources, serial: hasInit) { service in
        var candidates = byService[service, default: []]
        guard !project.model["services"][service]["pre_start"].array.isEmpty else {
          try candidates.forEach(changeRecord)
          return
        }
        try candidates.forEach(stopRecord)
        if restarting { candidates = try candidates.compactMap(currentContainer) }
        try runInitSteps(
          for: service, starting: candidates.filter { !$0.providerRelay }.map(\.id),
          check: waits.check)
        try candidates.forEach(startRecord)
      }
      return
    }
    var prerequisites: [String: Set<String>] = [:]
    for service in services {
      let dependencies = waits.prerequisites(of: service)
      prerequisites[service] = dependencies.union(dependencies.flatMap { prerequisites[$0] ?? [] })
    }
    var order = try lifecycleWorkOrder(
      records.map { $0.service ?? "" }, reverse: false, prerequisites: prerequisites)
    let completes = Set(services.filter { completionRule(for: $0, selected: services) != nil })
    if !completes.isEmpty {
      var finishing: [(index: Int, resources: LaunchResources)] = []
      for (index, record) in records.enumerated() {
        let resources = LaunchResources(record)
        for previous in finishing where previous.resources.conflictsWhileRunning(with: resources) {
          order.require(previous.index, before: index)
        }
        if let name = record.service, completes.contains(name) {
          finishing.append((index, resources))
        }
      }
    }
    _ = try parallelMap(records, after: order, perform: changeRecord)
  }

  private func lifecycleWorkOrder(
    _ names: [String], reverse: Bool, prerequisites: [String: Set<String>]? = nil
  ) throws -> ParallelOrder {
    var order = ParallelOrder(names.count)
    if !runsSerially {
      let byService = Dictionary(grouping: names.indices) { names[$0] }
      for (service, indices) in byService where project.services[service] != nil {
        let dependencies = try prerequisites?[service] ?? Set(project.order([service]).dropLast())
        for dependency in dependencies {
          for index in byService[dependency, default: []] {
            for relative in indices {
              if reverse {
                order.require(relative, before: index)
              } else {
                order.require(index, before: relative)
              }
            }
          }
        }
      }
    }
    return order
  }

  private func changeInReverseOrder(
    _ records: [ContainerRecord], perform: @escaping @Sendable (ContainerRecord) throws -> Void
  ) throws {
    let order = try lifecycleWorkOrder(records.map { $0.service ?? "" }, reverse: true)
    _ = try parallelMap(records, after: order, perform: perform)
  }

  func removeContainer(_ record: ContainerRecord, stop: ContainerStopPlan?) throws {
    if !record.isPreStartHook { try stopContainer(record, plan: stop) }
    if let current = try currentContainer(record) {
      let allowMissing = ["down", "rm"].contains(options.command) ? record : nil
      let remove = record.isPreStartHook ? ["delete", "--force"] : ["delete"]
      let removed = try withWatchRetirement(current) {
        try cli.report(.remove, .container(record.id), skippedWhen: !) {
          try runReplicaCommand(remove + ["--", record.id], allowingMissing: allowMissing)
        }
      }
      if removed && !cli.dryRun {
        project.notifyHostChanges(for: record)
        project.recordEvent("destroy", for: record)
      }
    }
    discardRemovedReplica(record)
  }

  func discardRemovedReplica(_ record: ContainerRecord) {
    guard !cli.dryRun else { return }
    if record.labels[Label.relayWorker] != nil,
      let runtime = try? ProviderRelayRuntime.load(project: project.name, id: record.id),
      (try? runtime.owns(record)) == true
    {
      runtime.discard()
    }
    discardRuntimeFiles(record.id)
  }

  func trackJobVolumes(_ volumes: [AnonymousVolume], cleanupFile: URL) throws {
    guard !volumes.isEmpty else { return }
    try drainJobVolumes(cleanupFile)
    try installJobVolumeCleanup(.allocated(volumes.map(\.name)), at: cleanupFile)
  }

  func drainJobVolumes(_ cleanupFile: URL) throws {
    let contents: Data
    do { contents = try Data(contentsOf: cleanupFile) } catch CocoaError.fileReadNoSuchFile {
      return
    }
    let volumes: [ResourceRecord]
    switch try JSONDecoder().decode(JobVolumeCleanup.self, from: contents) {
    case .allocated(let names):
      let owned = Set(names)
      volumes = try cli.resources("volume").filter {
        owned.contains($0.id) && $0.labels[Label.project] == project.name && isAnonymous($0)
      }
    case .retired(let records):
      volumes = try records.map(ResourceRecord.init)
    }
    try removeAnonymousVolumes(volumes, preservingChangedVolumes: true)
    try FileManager.default.removeItem(at: cleanupFile)
  }

  private enum JobVolumeCleanup: Codable {
    case allocated([String])
    case retired([Value])
  }

  private func installJobVolumeCleanup(_ cleanup: JobVolumeCleanup, at location: URL) throws {
    try RuntimeFile(location: location, contents: JSONEncoder().encode(cleanup), mode: 0o600)
      .install()
  }

  @discardableResult
  func deleteJobRun(_ record: ContainerRecord, inventory: [ContainerRecord], cleanupFile: URL)
    throws -> Bool
  {
    guard record.scheduled, record.operationFinished, record.project == project.name else {
      return false
    }
    try drainJobVolumes(cleanupFile)
    let volumes = try anonymousVolumes(removing: [record], inventory: inventory)
    guard let current = try cli.inventory().first(where: { $0.id == record.id }),
      current.isSameContainer(as: record), current.operationFinished,
      current.raw["status"]["startedDate"] == record.raw["status"]["startedDate"]
    else { return false }
    if !volumes.isEmpty {
      try installJobVolumeCleanup(.retired(volumes.map(\.raw)), at: cleanupFile)
    }
    _ = try cli.capture(["delete", "--", record.id])
    discardRuntimeFiles(record.id)
    return true
  }

  private func withWatchRetirement<T>(
    _ record: ContainerRecord, _ action: () throws -> T
  ) throws -> T {
    guard let update = session.watchExitUpdate.withLock({ $0 }) else { return try action() }
    try update(.retire(record))
    do {
      return try action()
    } catch {
      if let current = try? currentContainer(record), current.running,
        current.startIdentity == record.startIdentity
      {
        try? update(.enroll(current))
      }
      throw error
    }
  }

  private func stopContainer(
    _ record: ContainerRecord, plan: ContainerStopPlan?, foregroundStop: ForegroundStop? = nil
  ) throws {
    guard foregroundStop?.includes(record) != false else { return }
    var missing = false
    try project.stopping(record.id, dryRun: cli.dryRun) {
      guard let plan else { return }
      guard let current = try currentContainer(record) else {
        missing = true
        return
      }
      guard current.running else { return }
      if cli.watchCancellation != nil, record.running, current.startIdentity != record.startIdentity
      {
        throw ComposeError("container \(record.id) restarted while stopping")
      }
      if current.paused { try resume(current) }
      if let service = record.service, !record.oneOff && !record.providerRelay {
        do {
          try runHooks(
            .preStop, service: service, container: current, forwardOutput: foregroundStop != nil
          ) {
            try session.checkForegroundStartup()
            if foregroundStop?.isForcing == true { throw CancellationError() }
          }
        } catch is CancellationError where foregroundStop?.isForcing == true {
          return
        }
      }
      let signal =
        plan.settings.signal ?? current.raw["configuration"]["stopSignal"].string ?? "TERM"
      if let foregroundStop {
        try foregroundStop.stop(current, signal: signal, timeout: plan.timeout)
      } else {
        let stopped = try cli.report(.stop, .container(record.id), skippedWhen: !) {
          if cli.watchCancellation == nil, let time = Int32(exactly: plan.timeout), time >= 0 {
            let arguments = plan.settings.arguments(for: record.id, timeout: time)
            return try runReplicaCommand(
              arguments, allowingMissing: toleratesRemoval ? current : nil)
          }
          return try stopBySignal(current, signal: signal, timeout: plan.timeout)
        }
        guard stopped else {
          missing = true
          return
        }
      }
      if !cli.dryRun { project.recordEvent("stop", for: current) }
    }
    if plan != nil {
      if missing {
        if ["stop", "restart"].contains(options.command) { discardRemovedReplica(record) }
      } else {
        try modelRelay(for: record)?.release(in: self, deleteNetwork: false)
      }
      if record.running {
        if !cli.dryRun { project.notifyHostChanges(for: record) }
        refreshHosts(afterChangeTo: record.id)
      }
    }
  }

  private var toleratesRemoval: Bool {
    ["stop", "restart", "down", "rm"].contains(options.command)
  }

  private func stopBySignal(_ record: ContainerRecord, signal: String, timeout: Int) throws -> Bool
  {
    let update = session.watchExitUpdate.withLock { $0 }
    try update?(.beginStop(record))
    var signaled = false
    defer { try? update?(.endStop(record, signaled: signaled)) }
    func sameRun() throws -> ContainerRecord? {
      guard let current = try currentContainer(record) else { return nil }
      guard current.startIdentity == record.startIdentity else {
        throw ComposeError("container \(record.id) restarted while stopping")
      }
      return current
    }
    if cli.watchCancellation != nil {
      guard let current = try sameRun() else { return false }
      guard current.running else { return true }
    }
    do {
      try cli.runProgressCommand(["kill", "--signal", signal, "--", record.id])
    } catch let error as ComposeError {
      guard let current = try sameRun() else {
        if toleratesRemoval { return false }
        throw error
      }
      if current.running { throw error }
      return true
    }
    if cli.dryRun { return true }
    signaled = true
    let poll = DispatchSemaphore(value: 0)
    let deadline = shutdownDeadline(timeout)
    while let current = try sameRun() {
      if !current.running { return true }
      try cli.watchCancellation?.check()
      if ProcessInfo.processInfo.systemUptime >= deadline {
        return try runReplicaCommand(
          ["kill", "--signal", "KILL", "--", record.id],
          allowingMissing: toleratesRemoval ? current : nil)
      }
      _ = poll.wait(timeout: .now() + .milliseconds(100))
    }
    return false
  }

  func runReplicaCommand(
    _ arguments: [String], allowingMissing record: ContainerRecord?
  ) throws -> Bool {
    try runReplicaCommand(allowingMissing: record) {
      try cli.runProgressCommand(arguments)
    }
  }

  func runReplicaCommand(
    allowingMissing record: ContainerRecord?, check: () throws -> Void = {},
    perform: () throws -> Void
  ) throws -> Bool {
    do {
      try perform()
      return true
    } catch let error as ComposeError {
      try check()
      guard let record, try currentContainer(record) == nil else { throw error }
      return false
    }
  }

  func currentContainer(_ record: ContainerRecord) throws -> ContainerRecord? {
    if cli.dryRun { return record }
    guard let observed = try cli.inventory().first(where: { $0.id == record.id }) else {
      return nil
    }
    guard observed.isSameContainer(as: record) else {
      throw ComposeError(
        "container \(record.id) changed during reconciliation; retry \(options.command)")
    }
    return observed
  }

  private func isAnonymous(_ volume: ResourceRecord) -> Bool {
    volume.labels["com.apple.container.resource.anonymous"] != nil
      && (volume.labels[Label.project] == nil || volume.labels[Label.project] == project.name)
  }

  private func anonymousVolumes(
    removing records: [ContainerRecord], inventory: [ContainerRecord], orphanedJobRuns: Bool = false
  ) throws -> [ResourceRecord] {
    let includesWorkloadVolumes = options.has("volumes") || orphanedJobRuns
    let owners = includesWorkloadVolumes ? records : records.filter(\.isPreStartHook)
    guard !owners.isEmpty else { return [] }
    func volumes(_ record: ContainerRecord) -> [String] {
      record.raw["configuration"]["mounts"].array.compactMap { $0["type"]["volume"]["name"].string }
    }
    let removed = Set(records.map(\.id))
    let declared = project.model["volumes"].object.map {
      $1["name"].string ?? "\(project.name)_\($0)"
    }
    var candidates = Set(owners.flatMap(volumes)).subtracting(declared)
    guard !candidates.isEmpty else { return [] }
    let observed = orphanedJobRuns && !cli.dryRun ? try cli.inventory() : inventory
    candidates.subtract(observed.filter { !removed.contains($0.id) }.flatMap(volumes))
    guard !candidates.isEmpty else { return [] }
    return try cli.resources("volume").filter { volume in
      guard candidates.contains(volume.id), isAnonymous(volume) else { return false }
      if orphanedJobRuns {
        return volume.labels[Label.project] == project.name && volume.labels[Label.volume] == nil
      }
      if includesWorkloadVolumes { return true }
      guard volume.labels[Label.project] == project.name, let runID = volume.labels[Label.runID]
      else { return false }
      return owners.contains { $0.labels[Label.runID] == runID && volumes($0).contains(volume.id) }
    }.sorted { $0.id < $1.id }
  }

  private func removeAnonymousVolumes(
    _ volumes: [ResourceRecord], preservingChangedVolumes: Bool = false
  ) throws {
    guard !volumes.isEmpty else { return }
    let existing = cli.dryRun ? volumes : try cli.resources("volume")
    let remaining = cli.dryRun ? [] : try cli.inventory()
    for volume in volumes {
      if remaining.contains(where: { $0.usesResource("volume", named: volume.id) }) { continue }
      guard let resource = existing.first(where: { $0.id == volume.id }) else { continue }
      guard resource.raw["configuration"] == volume.raw["configuration"] else {
        if preservingChangedVolumes { continue }
        throw ComposeError(
          "volume \(volume.id) changed during reconciliation; retry \(options.command)")
      }
      try cli.run(["volume", "delete", "--", volume.id], .remove, .volume(volume.id))
    }
  }

  func stopPlans(_ records: [ContainerRecord]) throws -> [String: ContainerStopPlan] {
    let timeout = options.seconds("timeout")
    var result: [String: ContainerStopPlan] = [:]
    for record in records where record.running || project.isSupervised(record.id) {
      if let name = record.service, !record.oneOff && !record.providerRelay {
        try validateHooks(for: name)
      }
      let service = project.model[record.scheduled ? "jobs" : "services"][record.service ?? ""]
      let stop = try ContainerStopSettings(record, fallback: service)
      result[record.id] = ContainerStopPlan(settings: stop, timeout: timeout ?? stop.seconds)
    }
    return result
  }

  var removesOrphans: Bool { options.removesOrphans }

  var ignoresOrphans: Bool { composeEnvironmentFlag(project.environment["COMPOSE_IGNORE_ORPHANS"]) }

  private func attachSelection(_ requested: [String], selected: [String]) throws -> [String] {
    let attachOnly = options.values("attach")
    let omitted = Set(options.values("no-attach"))
    let all = options.has("attach-dependencies") || requested.isEmpty
    if let unknown = attachOnly.sorted().first(where: { !selected.contains($0) }) {
      throw ComposeError("service \(unknown) was not selected for up")
    }
    let candidates = attachOnly.isEmpty ? (all ? selected : requested) : attachOnly
    return candidates.filter {
      !project.hasProvider($0) && !omitted.contains($0)
        && (!attachOnly.isEmpty || project.model["services"][$0]["attach"].bool != false)
    }
  }

}

struct ContainerStopPlan {
  let settings: ContainerStopSettings
  let timeout: Int
}

func shutdownDeadline(_ seconds: Int) -> Double {
  seconds < 0 ? .infinity : ProcessInfo.processInfo.systemUptime + Double(seconds)
}

func containerIndex(_ inventory: [ContainerRecord]) throws -> [String: ContainerRecord] {
  var records: [String: ContainerRecord] = [:]
  for record in inventory {
    guard records.updateValue(record, forKey: record.id) == nil else {
      throw ComposeError("container list contains duplicate ID \(record.id)")
    }
  }
  return records
}
