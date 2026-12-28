import Foundation

extension Engine {
  func validateInitSteps(for service: String, plannedVolumes: [String: [InheritedVolume]]) throws {
    for (index, step) in project.model["services"][service]["pre_start"].array.enumerated() {
      _ = try initStep(
        service, index: index, step: step, replica: nil, scaled: false,
        plannedVolumes: plannedVolumes)
    }
  }

  func runInitSteps(
    for service: String, starting ids: [String], previewReplicas: [ContainerRecord]? = nil,
    check: () throws -> Void
  ) throws {
    let steps = project.model["services"][service]["pre_start"].array
    guard !ids.isEmpty, !steps.isEmpty else { return }
    let replicas = try previewReplicas ?? records([service])
    if cli.dryRun {
      let byID = Dictionary(uniqueKeysWithValues: replicas.map { ($0.id, $0) })
      let pending = ids.filter { id in byID[id].map(hasStarted) != true }
      guard !pending.isEmpty else { return }
      let sharedComplete = replicas.contains(where: hasStarted)
      let serviceHash = try project.serviceHash(service)
      for (index, step) in steps.enumerated() {
        let perReplica = step["per_replica"].bool == true
        if !perReplica && sharedComplete { continue }
        let targets = perReplica ? pending : Array(pending.prefix(1))
        let count = targets.count { id in
          guard let replica = byID[id] else { return true }
          return !hasInitReceipt(initReceipt(for: replica, index: index, serviceHash: serviceHash))
        }
        if count == 0 { continue }
        cli.progressNote(
          "[dry-run] run \(service).pre_start[\(index)] x \(count)", resource: .service(service),
          text: "Running pre_start[\(index)]", details: "Runs: \(count)")
      }
      return
    }
    let starting = replicas.filter { ids.contains($0.id) }
    guard starting.count == ids.count else {
      throw ComposeError("containers changed before \(service).pre_start. Retry up")
    }
    guard starting.contains(where: { !hasStarted($0) }) else { return }
    let engine = try resolvingModels(for: steps)
    let serviceHash = try engine.project.serviceHash(service)
    for (index, step) in steps.enumerated() {
      let perReplica = step["per_replica"].bool == true
      let path = "services.\(service).pre_start[\(index)]"
      if !perReplica && replicas.contains(where: hasStarted) { continue }
      let targets = perReplica ? starting : Array(starting.prefix(1))
      for replica in targets where !hasStarted(replica) {
        try check()
        guard replica.configHash == serviceHash else {
          throw ComposeError("\(path) does not match \(replica.id). Run up to reconcile it first")
        }
        let receipt = initReceipt(for: replica, index: index, serviceHash: serviceHash)
        if hasInitReceipt(receipt) { continue }
        let runID = UUID().uuidString.lowercased()
        let runner = try engine.initStep(
          service, index: index, step: step, replica: replica, scaled: replicas.count > 1,
          runID: runID)
        let inventory = try cli.inventory()
        if let occupied = inventory.first(where: {
          $0.id == runner.id
            || ($0.project == project.name && $0.service == service && $0.oneOff
              && $0.isPreStartHook && $0.labels[Label.hookIndex] == String(index)
              && $0.index == replica.index)
        }) {
          throw ComposeError("\(path) cannot use occupied container name \(occupied.id)")
        }
        var reservations = LaunchReservations(inventory)
        try reservations.reserve(runner.launch.resources, for: runner.id, completesBeforeNext: true)
        let manager = FileManager.default
        let handshake = manager.temporaryDirectory.appendingPathComponent("compose-init-\(runID)")
        try manager.createDirectory(
          at: handshake, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: handshake) }
        let cidfile = handshake.appendingPathComponent("cid")
        var command = try runner.launch.resolvingEntrypoint(in: runner.engine).command(using: cli)
        command.arguments.insert(
          contentsOf: ["--label", "\(Label.runID)=\(runID)", "--cidfile", cidfile.path], at: 1)
        try runner.engine.ensureResources(for: [service])
        try runner.engine.ensureBindDirectories(runner.launch.bindDirectories, service: service)
        let createdVolumes = try runner.engine.createAnonymousVolumes(
          runner.launch.newAnonymousVolumes, initRunID: runID)
        var discardVolumes = true
        defer {
          if discardVolumes {
            runner.engine.discardUnusedAnonymousVolumes(createdVolumes, initRunID: runID)
          }
        }
        let prepared = try command.prepare()
        defer { prepared.close() }
        let output = HookOutput(options: options)
        try runner.engine.installRuntimeFiles(runner.launch, id: runner.id)
        var launched = false
        defer {
          if launched {
            let acknowledged = (try? Data(contentsOf: cidfile)) == Data(runner.id.utf8)
            discardVolumes = runner.engine.finishAutoRemoval(
              id: runner.id, service: service, runID: runID,
              owner: .initStep(publicationConfirmed: acknowledged))
          } else {
            runner.engine.discardRuntimeFiles(runner.id)
          }
        }
        let mirrors = try runner.launch.bindFileMirrors.map { try $0.observe() }
        defer { withExtendedLifetime(mirrors) {} }
        cli.relinquishProgress()
        let status = try SupervisedCommand.runInitStep(
          cli.process(prepared.arguments), cli: cli, output: output, launched: &launched,
          check: check)
        guard status == 0 else {
          let image = runner.engine.project.imageName(service)
          throw ComposeError(
            "\(path) launcher exited with status \(status) (runner \(runner.id), image \(image))\(output.diagnostic)",
            code: status)
        }
        try receipt.install()
      }
    }
  }

  private func initReceipt(for replica: ContainerRecord, index: Int, serviceHash: String)
    -> RuntimeFile
  {
    let location = project.runtimeFiles(replica.id).appendingPathComponent("pre-start-\(index)")
    let created = replica.raw["configuration"]["creationDate"].string ?? ""
    let contents = Data(digest(serviceHash + "/" + created).utf8)
    return RuntimeFile(location: location, contents: contents, mode: 0o600)
  }

  private func hasInitReceipt(_ receipt: RuntimeFile) -> Bool {
    (try? Data(contentsOf: receipt.location)) == receipt.contents
  }

  private func hasStarted(_ replica: ContainerRecord) -> Bool {
    replica.running || !replica.raw["status"]["startedDate"].isNull
  }

  private func initStep(
    _ service: String, index: Int, step: Value, replica: ContainerRecord?, scaled: Bool,
    runID: String? = nil, plannedVolumes: [String: [InheritedVolume]] = [:]
  ) throws -> (id: String, engine: Engine, launch: ContainerLaunch) {
    let path = "services.\(service).pre_start[\(index)]"
    var fields = step.object
    let perReplica = fields.removeValue(forKey: "per_replica")?.bool == true
    let parent = project.model["services"][service]
    if step["image"].isNull { fields["image"] = .string(project.imageName(service)) }
    if let mode = step["network_mode"].string, !mode.isEmpty { fields["networks"] = nil }
    let declared = step["volumes"].array
    let parentTmpfs = Set(parent["tmpfs"].strings)
    let tmpfsTargets = step["tmpfs"].strings.map { spec in
      (spec: spec, target: cleanContainerPath(String(spec.prefix { $0 != ":" })))
    }
    let declaredTmpfs = Set(tmpfsTargets.filter { !parentTmpfs.contains($0.spec) }.map(\.target))
    var replaced = Set(declared.compactMap { $0["target"].string }).union(declaredTmpfs)
    for kind in ["configs", "secrets"] {
      for resource in step[kind].array where !parent[kind].array.contains(resource) {
        guard let source = resource["source"].string, !project.model[kind][source]["file"].isNull
        else { continue }
        replaced.insert(
          cleanContainerPath(fileMountDestination(resource, kind: kind, source: source)))
      }
    }
    let shareInstance = !scaled || perReplica
    fields["tmpfs"] = .array(
      tmpfsTargets.filter {
        !parentTmpfs.contains($0.spec) || (shareInstance && !replaced.contains($0.target))
      }.map { .string($0.spec) })
    var shared = parent["volumes"].array.filter { mount in
      if let target = mount["target"].string, replaced.contains(target) { return false }
      return shareInstance || !mount["source"].isNull
    }
    let mounts = replica?.raw["configuration"]["mounts"].array ?? []
    let inherited = mounts.filter { mount in
      guard shareInstance, let target = mount["destination"].string else { return false }
      return !mount["type"]["volume"]["name"].isNull && !replaced.contains(target)
    }
    let declaredTargets = Set(shared.compactMap { $0["target"].string })
    for mount in inherited {
      guard let target = mount["destination"].string, !declaredTargets.contains(target) else {
        continue
      }
      shared.append([
        "type": "volume", "target": .string(target), "volume": ["nocopy": true],
        "read_only": .bool(mount["options"].strings.contains("ro")),
      ])
    }
    fields["volumes"] = .array(shared + declared)
    var definition = project
    definition.model["services"][service] = .object(fields)
    var flags: [String: [String]] = ["rm": [], "no-TTY": [], "interactive=false": [], "quiet": []]
    for key in ["pull", "quiet-pull"] { flags[key] = options.flags[key] }
    let engine = Engine(project: definition, options: options.nested("run", flags: flags), cli: cli)
    let number = replica?.index ?? 1
    let id = "cc-init-" + (runID ?? "validation")
    let anonymous = Set(inherited.compactMap { $0["type"]["volume"]["name"].string })
    do {
      let defaults =
        try replica == nil
        ? ImageLaunchDefaults() : engine.localImageDefaults(for: service)
      let launch = try engine.containerLaunch(
        service: service, index: number, name: id, oneOff: true, existing: replica,
        anonymousVolumes: anonymous, initStep: index, exportedMounts: plannedVolumes,
        imageDefaults: defaults)
      return (id, engine, launch)
    } catch {
      throw ComposeError("\(path): \(error.localizedDescription)")
    }
  }
}
