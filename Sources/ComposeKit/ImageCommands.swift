import Foundation

import class ContainerizationOCI.Reference

extension Engine {
  func manageImages() async throws {
    let withDependencies = options.has("with-dependencies") || options.has("include-deps")
    let names = try project.order(options.arguments, dependencies: withDependencies ? .all : .none)
    switch options.command {
    case "build":
      if options.has("print") {
        if let plan = try bakePlan(for: names) { print(try plan.definition.json(pretty: true)) }
        return
      }
      switch try BuildBackend(options: options) {
      case .apple:
        break
      case .buildx(let name):
        let build = try BuildxBuild(name, services: names, engine: self)
        try build.run(cli)
        try await pushBuildTags(build.pushTags)
        return
      }
      if options.has("check") {
        throw ComposeError(
          "Apple container build does not run BuildKit lint. Select a named Buildx builder with --builder, or use --print --check to export the lint targets"
        )
      }
      let builds = try names.compactMap { name -> ImageBuild? in
        guard !project.model["services"][name]["build"].isNull else { return nil }
        let service = try ImageService(name, project: project)
        return service.hasBuild ? try ImageBuild(service, project: project, options: options) : nil
      }
      try runBuilds(builds)
      let pushTags: [ImagePushTags] = builds.compactMap { build in
        guard project.services[build.service]?["image"].string?.isEmpty == false else {
          return nil
        }
        return (build.service, build.tags.map(\.reference))
      }
      try await pushBuildTags(pushTags)
    case "pull":
      let value = options.value("policy") ?? ""
      let policy = value.isEmpty ? nil : try ImagePolicy(value)
      let providers = try names.compactMap { try project.provider($0) }
      let local = try pullImages(names, override: policy)
      let external = Result { try pullProviderImages(providers, explicit: true) }
      if case .failure(let localError) = local, case .failure(let externalError) = external {
        throw ComposeError(
          "\(localError)\n\(externalError)", code: (localError as? ComposeError)?.code ?? 1)
      }
      try local.get()
      try external.get()
    case "push":
      let policy: ImagePushPolicy =
        if options.has("ignore-push-failures") {
          .ignoreFailures
        } else if options.has("ignore-missing") { .ignoreMissing } else { .standard }
      let images = try pushTargets(names, policy: policy)
      if cli.dryRun {
        for image in images { try transfer("push", image.get().target) }
      } else {
        try await pushImages(images, policy: policy)
      }
    default:
      throw ComposeError("\(options.command) is not an image command")
    }
  }

  private func pushBuildTags(_ tags: [ImagePushTags]) async throws {
    guard options.has("push"), !options.has("check") else { return }
    if cli.dryRun {
      var seen: Set<String> = []
      for entry in tags {
        for reference in entry.references where seen.insert(reference).inserted {
          try transfer("push", ImageTarget(reference, platform: nil))
        }
      }
    } else {
      let plan = try planPushTags(tags, policy: .standard)
      try await pushImages(plan, policy: .standard)
    }
  }

  func pushImages(
    _ images: [Result<ImagePush, any Error>], policy: ImagePushPolicy, insecureDomain: String? = nil
  ) async throws {
    let quiet = options.has("quiet")
    try await withThrowingTaskGroup(of: Void.self) { group in
      for (offset, planned) in images.enumerated() {
        if options.parallelLimit > 0 && offset >= options.parallelLimit {
          try await group.next()
        }
        group.addTask {
          let image = try planned.get()
          try await cli.reportPush(image.target.reference, ignoreFailures: policy.ignoresFailures) {
            try await image.publish(cli: cli, quiet: quiet, insecureDomain: insecureDomain)
          }
        }
      }
      try await group.waitForAll()
    }
  }

  private func runBuilds(_ builds: [ImageBuild]) throws {
    guard builds.filter(\.consumesStdin).count <= 1 else {
      throw ComposeError("build stdin can only be used by one service")
    }
    guard builds.count > 1 else {
      try builds.first?.run(cli)
      return
    }
    let byService = Dictionary(uniqueKeysWithValues: builds.map { ($0.service, $0) })
    let ordered = try project.order(builds.map(\.service)).compactMap { byService[$0] }
    let indices = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1.service, $0) })
    var order = ParallelOrder(ordered.count)
    for (index, build) in ordered.enumerated() {
      for dependency in try project.order([build.service]).dropLast() {
        if let predecessor = indices[dependency] { order.require(predecessor, before: index) }
      }
    }
    order.serialize(ordered.map { $0.tags.map(\.storeKey) })
    _ = try parallelMap(ordered, after: order) { try $0.run(cli) }
  }

  func prepareImages(
    _ services: [String], providers: ProviderBuildImages? = nil
  ) throws -> ImagePreparation {
    guard !options.has("build") || !options.has("no-build") else {
      throw ComposeError("--build and --no-build are mutually exclusive")
    }
    let override = try options.value("pull").map(ImagePolicy.lifecycleOverride)
    func effectivePolicy(_ service: ImageService) throws -> ImagePolicy {
      if options.has("build") && service.hasBuild { return .build }
      return try override ?? ImagePolicy(service.config, default: "missing")
    }
    let backend = Result { try BuildBackend(options: options) }
    var seen: Set<String> = []
    let selected = try services.filter { seen.insert($0).inserted }.map {
      try ImageService($0, project: project)
    }
    var dependenciesByService: [String: [ImageDependency]] = [:]
    var requiredPlatforms: [String: Set<ImagePlatform>] = [:]
    for service in selected {
      let dependencies = try service.dependentImages(in: project)
      dependenciesByService[service.name] = dependencies
      for target in [service.target] + dependencies.map(\.selection) {
        if let platform = target.platform {
          requiredPlatforms[target.reference, default: []].insert(platform)
        }
      }
    }
    func planBuild(_ service: ImageService, targets: ImageBuildTargets? = nil) throws
      -> LifecycleImageBuild
    {
      let targets =
        try targets
        ?? service.buildTargets(
          forLifecycle: true, requiredPlatforms: requiredPlatforms)
      switch try backend.get() {
      case .apple:
        return .apple(try ImageBuild(service, project: project, options: options, targets: targets))
      case .buildx:
        return .buildx(service.name, targets)
      }
    }
    var inspected: [String: ImageInspection] = [:]
    var plans: [(service: ImageService, action: ImageAction)] = []
    var missing: [ImageService] = []
    for service in selected {
      let policy = try effectivePolicy(service)
      let canBuild = service.hasBuild && !options.has("no-build")
      if policy == .build && canBuild {
        plans.append((service, .build(try planBuild(service))))
        continue
      }

      let local = try inspectImage(service.target.reference, cache: &inspected)
      let localDigest = local.digest(for: service.target)
      let useLocal = localDigest != nil
      if service.hasImage && policy.shouldPull(service.target, local: localDigest) {
        plans.append((service, .pull(canBuild: canBuild, hasLocal: useLocal)))
      } else if useLocal {
        plans.append((service, .reuse))
      } else if canBuild {
        plans.append((service, .build(try planBuild(service))))
      } else {
        missing.append(service)
        plans.append((service, .reuse))
      }
    }

    var pullOutcomes: [ImageTarget: ImagePullOutcome] = [:]
    if !runsSerially {
      var seen: Set<ImageTarget> = []
      let targets = plans.compactMap { service, action -> ImageTarget? in
        guard case .pull = action, seen.insert(service.target).inserted else { return nil }
        return service.target
      }
      var order = ParallelOrder(targets.count)
      order.serialize(targets.map { [$0.storeKey] })
      let outcomes = try parallelMap(targets, after: order) { pullOutcome($0) }
      pullOutcomes = Dictionary(uniqueKeysWithValues: zip(targets, outcomes))
    }
    var builds: [LifecycleImageBuild] = []
    var planned: Set<ImageTarget> = []
    var failedPulls: [(ImageTarget, any Error)] = []
    for (service, action) in plans {
      switch action {
      case .reuse:
        continue
      case .build(let build):
        builds.append(build)
      case .pull(let canBuild, let hasLocal):
        let target = service.target
        let outcome = pullOutcomes[target] ?? pullOutcome(target)
        pullOutcomes[target] = outcome
        switch outcome {
        case .pulled:
          planned.insert(try target.selected)
          inspected.removeValue(forKey: target.lookupKey)
        case .failed(let error):
          guard canBuild else {
            failedPulls.append((target, error))
            continue
          }
          if hasLocal {
            cli.progressWarning(
              "pulling \(target.description) failed for service \(service.name). Using its local image",
              resource: .image(target.reference), text: "Using local image")
            continue
          }
          builds.append(try planBuild(service))
          cli.progressWarning(
            "pulling \(target.description) failed for service \(service.name). Building its image from source",
            resource: .image(target.reference), text: "Building image from source")
        }
      }
    }

    var seenBuildxServices: Set<String> = []
    func linkedBuilds(for builds: [LifecycleImageBuild]) throws -> [LifecycleImageBuild] {
      let names = builds.compactMap(\.buildxService)
      seenBuildxServices.formUnion(names)
      return try project.buildContextDependencies(for: names).sorted().compactMap { name in
        guard seenBuildxServices.insert(name).inserted else { return nil }
        let service = try ImageService(
          name, project: project, config: project.disabledServices[name])
        let target = service.target
        guard try !planned.contains(target.selected),
          try inspectImage(target.reference, cache: &inspected).digest(for: target) == nil
        else { return nil }
        return try planBuild(service)
      }
    }
    builds += try linkedBuilds(for: builds)

    var deferredProviders: [ImageService] = []
    var ownedTags = Set<String>()
    var providerTags = Set<String>()
    func planProvider(_ service: ImageService, in providers: ProviderBuildImages) throws
      -> LifecycleImageBuild
    {
      let targets = try service.buildTargets(
        forLifecycle: true, requiredPlatforms: requiredPlatforms)
      guard let primary = targets.tags.first else {
        throw ComposeError("missing provider image tag")
      }
      let tag =
        try ownedTags.insert(primary.lookupKey).inserted
        ? primary : providers.stage(service.name, platform: primary.platform)
      let extra = targets.tags.dropFirst().filter {
        !providerTags.contains($0.lookupKey) && ownedTags.insert($0.lookupKey).inserted
      }
      return try planBuild(
        service, targets: ImageBuildTargets(platforms: targets.platforms, tags: [tag] + extra))
    }
    if let providers, !providers.services.isEmpty, !options.has("no-build") {
      let outputs = try builds.flatMap { try $0.outputs }
      var produced = ImageOutputs(outputs)
      ownedTags = Set(outputs.map(\.lookupKey))
      let missingNames = Set(missing.map(\.name))
      for service in selected {
        if !missingNames.contains(service.name) { ownedTags.insert(service.target.lookupKey) }
        for dependency in dependenciesByService[service.name] ?? [] {
          ownedTags.insert(dependency.selection.lookupKey)
        }
      }
      let candidates = try providers.services.compactMap { provider -> ImageService? in
        let config = project.model["services"][provider.name]
        guard !config["build"].isNull || config["image"].string != nil else { return nil }
        return try ImageService(provider.name, project: project, config: config)
      }
      providerTags = Set(candidates.map { $0.target.lookupKey })
      var providerBuilds: [LifecycleImageBuild] = []
      for service in candidates where service.hasBuild {
        let target = service.target
        if try effectivePolicy(service) != .build {
          if produced.contains(target, allowingBuilderDefault: false) { continue }
          if produced.contains(target, allowingBuilderDefault: true) {
            deferredProviders.append(service)
            continue
          }
          if !produced.hasReference(target),
            try planned.contains(target.selected)
              || inspectImage(target.reference, cache: &inspected).digest(for: target) != nil
          {
            ownedTags.insert(target.lookupKey)
            continue
          }
        }
        let build = try planProvider(service, in: providers)
        try produced.add(build.outputs)
        providerBuilds.append(build)
      }
      builds += providerBuilds
      builds += try linkedBuilds(for: providerBuilds)
    }

    var expectedOutputs = try Set(builds.flatMap { try $0.outputs })
    let expectedImages = ImageOutputs(expectedOutputs)
    for (target, error) in failedPulls
    where try !planned.contains(target.selected)
      && !expectedImages.contains(target, allowingBuilderDefault: true)
    {
      throw error
    }
    for service in missing
    where try !planned.contains(service.target.selected)
      && !expectedImages.contains(service.target, allowingBuilderDefault: true)
    {
      let reason = options.has("no-build") ? " and building is disabled by --no-build" : ""
      throw ComposeError(
        "service \(service.name) has no usable local image \(service.target.description)\(reason)")
    }

    func runLifecycleBuilds(_ builds: [LifecycleImageBuild]) throws {
      guard !builds.isEmpty else { return }
      switch try backend.get() {
      case .apple:
        try runBuilds(
          builds.compactMap { if case .apple(let build) = $0 { build } else { nil } })
      case .buildx(let builder):
        let targets = Dictionary(
          builds.compactMap { build -> (String, ImageBuildTargets)? in
            if case .buildx(let name, let targets) = build { return (name, targets) }
            return nil
          }, uniquingKeysWith: { first, _ in first })
        try BuildxBuild(
          builder, services: targets.keys.sorted(), engine: self, lifecycleTargets: targets
        ).run(cli)
      }
    }

    try runLifecycleBuilds(builds)
    for target in expectedOutputs { inspected.removeValue(forKey: target.lookupKey) }
    if let providers, !deferredProviders.isEmpty, !cli.dryRun {
      ownedTags.formUnion(expectedOutputs.map(\.lookupKey))
      var fallback: [LifecycleImageBuild] = []
      for service in deferredProviders {
        let target = service.target
        guard try inspectImage(target.reference, cache: &inspected).digest(for: target) == nil
        else { continue }
        fallback.append(try planProvider(service, in: providers))
      }
      fallback += try linkedBuilds(for: fallback)
      try runLifecycleBuilds(fallback)
      for target in try fallback.flatMap({ try $0.outputs }) {
        expectedOutputs.insert(target)
        inspected.removeValue(forKey: target.lookupKey)
      }
    }
    let builtImages: Set<ImageTarget> =
      cli.dryRun
      ? expectedOutputs
      : try Set(
        expectedOutputs.flatMap { target -> [ImageTarget] in
          if target.platform != nil { return [target] }
          let local = try inspectImage(target.reference, cache: &inspected)
          if local.platforms.isEmpty, local.digest(for: target) != nil { return [target] }
          return try local.platforms.map {
            try ImageTarget(target.reference, platform: $0)
          }
        })
    let built = ImageOutputs(builtImages)
    func builtImage(_ target: ImageTarget) -> Bool {
      built.contains(target, allowingBuilderDefault: cli.dryRun)
    }
    for (target, error) in failedPulls
    where try !planned.contains(target.selected) && !builtImage(target) {
      throw error
    }
    var dependencies: [ImageTarget] = []
    var seenDependencies: Set<ImageTarget> = []
    var pulls: [ImageTarget] = []
    var scheduledPulls = Set(pullOutcomes.keys)
    for (service, _) in plans {
      let policy = try effectivePolicy(service).dependent
      for dependency in dependenciesByService[service.name, default: []] {
        let target = dependency.pull
        let selected = dependency.selection
        if seenDependencies.insert(selected).inserted { dependencies.append(selected) }
        guard !builtImage(selected), !scheduledPulls.contains(target) else { continue }
        let local = try inspectImage(target.reference, cache: &inspected).digest(for: selected)
        if policy.shouldPull(target, local: local) {
          pulls.append(target)
          scheduledPulls.insert(target)
          planned.insert(try selected.selected)
        }
      }
    }
    var order = ParallelOrder(pulls.count)
    order.serialize(pulls.map { [$0.storeKey] })
    _ = try parallelMap(pulls, after: order) { try transfer("pull", $0) }
    for target in pulls {
      inspected.removeValue(forKey: target.lookupKey)
    }

    var prepared: [ImageTarget: String] = [:]
    for target in dependencies {
      if try cli.dryRun && (planned.contains(target.selected) || builtImage(target)) { continue }
      let local = try inspectImage(target.reference, cache: &inspected)
      guard local.digest(for: target) != nil else {
        throw ComposeError("dependent image \(target) is not available locally")
      }
      prepared[target] = try local.manifest(for: local.launchTarget(target))
    }

    var digests: [String: String] = [:]
    var manifests: [String: String] = [:]
    for (service, _) in plans {
      let target = service.target
      if try cli.dryRun && (planned.contains(target.selected) || builtImage(target)) { continue }
      let local = try inspectImage(target.reference, cache: &inspected)
      guard let digest = local.digest(for: target) else {
        throw ComposeError(
          "service \(service.name) has no usable local image \(target.description) after image preparation"
        )
      }
      digests[service.name] = digest
      if !cli.dryRun {
        let selected = try local.launchTarget(target)
        prepared[selected] = local.manifest(for: selected)
        manifests[service.name] = prepared[selected]
      }
    }
    if !cli.dryRun {
      let mainPulls = pullOutcomes.compactMap { target, outcome -> ImageTarget? in
        if case .pulled = outcome { return target }
        return nil
      }
      for target in mainPulls + pulls {
        if let digest = try inspectImage(target.reference, cache: &inspected).digest(for: target) {
          PullReceipt.record(target, digest: digest)
        }
      }
    }
    let platforms = Dictionary(
      uniqueKeysWithValues: selected.compactMap { service in
        service.target.platform.map { (service.name, $0) }
      })
    return ImagePreparation(
      digests: digests, builtImages: builtImages,
      defaults: try imageDefaults(manifests), manifests: prepared, platforms: platforms)
  }

  func localImageDefaults(for service: String) throws -> ImageLaunchDefaults {
    let source = try ImageService(service, project: project).target
    var inspected: [String: ImageInspection] = [:]
    let local = try inspectImage(source.reference, cache: &inspected)
    guard local.digest(for: source) != nil else {
      throw ComposeError(
        "image \(source) is not available locally. Run container compose pull first")
    }
    guard let manifest = try local.manifest(for: local.launchTarget(source)) else {
      return ImageLaunchDefaults()
    }
    return try imageDefaults([service: manifest])[service] ?? ImageLaunchDefaults()
  }

  private func imageDefaults(_ manifests: [String: String]) throws -> [String: ImageLaunchDefaults]
  {
    guard !manifests.isEmpty else { return [:] }
    let store = try StoredImageConfig(cli: cli)
    var cache: [String: ImageLaunchDefaults] = [:]
    var result: [String: ImageLaunchDefaults] = [:]
    for (name, digest) in manifests {
      let defaults = try cache[digest] ?? ImageLaunchDefaults(store.read(image: digest)["config"])
      cache[digest] = defaults
      if defaults != ImageLaunchDefaults() { result[name] = defaults }
    }
    return result
  }

  func pullProviderImages(
    _ providers: [ProviderService], explicit: Bool, builtImages: Set<ImageTarget> = [],
    executables: [String: String] = [:], stagedImages: [String: String] = [:]
  ) throws {
    let override = options.value(explicit ? "policy" : "pull")
    let built = ImageOutputs(builtImages)
    let phase = ParallelOrder(providers.count)
    let outcomes: [Result<Void, any Error>] = try parallelMap(providers, after: phase) { provider in
      Result {
        let config = project.model["services"][provider.name]
        guard !config["build"].isNull || config["image"].string?.isEmpty == false else { return }
        let service = try ImageService(provider.name, project: project, config: config)
        let effectivePolicy = override ?? config["pull_policy"].string
        let stagedReference = stagedImages[provider.name]
        let useLocal =
          service.hasBuild
          && (!service.hasImage || effectivePolicy == "build" || stagedReference != nil
            || built.contains(service.target, allowingBuilderDefault: cli.dryRun))
        let image = ProviderImage(
          reference: service.target.reference, platform: service.target.platform,
          source: useLocal ? .local : .registry, policy: explicit ? "always" : "missing",
          stagedReference: stagedReference)
        _ = try providerClient.run(
          .pull, service: provider, config: config, image: image,
          expectedExecutable: executables[provider.name])
      }
    }
    let failures = outcomes.compactMap { outcome -> (any Error)? in
      if case .failure(let error) = outcome { return error }
      return nil
    }
    if explicit && options.has("ignore-pull-failures") {
      for error in failures {
        cli.progressWarning(
          String(describing: error), resource: .compose, text: "Provider image pull failed")
      }
    } else if let first = failures.first {
      if failures.count == 1 { throw first }
      throw ComposeError(
        failures.map { String(describing: $0) }.joined(separator: "\n"),
        code: (first as? ComposeError)?.code ?? 1)
    }
  }

  private func pullImages(
    _ names: [String], override: ImagePolicy?
  ) throws -> Result<Void, any Error> {
    let services = try names.compactMap { name -> ImageService? in
      let config = project.model["services"][name]
      if config["image"].string?.isEmpty != false {
        cli.skipped(.named(name), reason: "No image to be pulled")
        if config["pre_start"].array.isEmpty,
          !config["volumes"].array.contains(where: { $0["type"] == "image" })
        {
          return nil
        }
      }
      return try ImageService(name, project: project, config: config)
    }
    let buildable = Set(services.filter { $0.hasBuild && $0.hasImage }.map { $0.target.reference })
    var inspected: [String: ImageInspection] = [:]
    var pulls: [(target: ImageTarget, canBuildInstead: Bool)] = []
    var seen: Set<ImageTarget> = []
    func schedule(_ target: ImageTarget, policy: ImagePolicy, dependent: Bool, canBuild: Bool)
      throws
    {
      let resource = ProgressResource.image(target.reference)
      guard policy != .never, policy != .build else {
        if !dependent { cli.skipped(resource) }
        return
      }
      if policy == .missing && !target.hasLatestTag {
        let local = try inspectImage(target.reference, cache: &inspected)
        if local.digest(for: target) != nil {
          cli.skipped(resource, reason: "Image is already present locally")
          return
        }
      }
      if canBuild && options.has("ignore-buildable") {
        cli.skipped(resource, reason: "Image can be built")
        return
      }
      guard seen.insert(target).inserted else { return }
      pulls.append((target, dependent && canBuild))
    }
    for service in services where service.hasImage {
      try schedule(
        service.target, policy: override ?? ImagePolicy(service.config, default: "always"),
        dependent: false, canBuild: service.hasBuild)
    }
    for service in services {
      let policy =
        try (service.hasImage ? override : nil)
        ?? ImagePolicy(service.config, default: "always")
      for dependency in try service.dependentImages(in: project) {
        let target = dependency.pull
        try schedule(
          target, policy: policy.dependent, dependent: true,
          canBuild: buildable.contains(target.reference))
      }
    }
    var order = ParallelOrder(pulls.count)
    order.serialize(pulls.map { [$0.target.storeKey] })
    return Result {
      _ = try parallelMap(pulls, after: order) { target, canBuildInstead in
        do {
          try transfer("pull", target)
          var fresh: [String: ImageInspection] = [:]
          if !cli.dryRun,
            let digest = try? inspectImage(target.reference, cache: &fresh).digest(for: target)
          {
            PullReceipt.record(target, digest: digest)
          }
        } catch {
          if canBuildInstead { return }
          guard options.has("ignore-pull-failures") else { throw error }
          cli.progressWarning(
            "pulling \(target.description) failed: \(error)", resource: .image(target.reference),
            text: "Pull failed")
        }
      }
    }
  }

  func pushTargets(_ names: [String], policy: ImagePushPolicy) throws
    -> [Result<ImagePush, any Error>]
  {
    var tags: [ImagePushTags] = []
    for name in names {
      let config = project.model["services"][name]
      guard let image = config["image"].string, !image.isEmpty else {
        if policy == .publish && config["provider"].isNull {
          throw ComposeError("service.image is mandatory to push an image for service \(name)")
        }
        cli.skipped(.named(name))
        continue
      }
      guard !config["build"].isNull else {
        cli.skipped(.named(name))
        continue
      }
      tags.append((name, [image] + config["build"]["tags"].strings))
    }
    return try planPushTags(tags, policy: policy)
  }

  private func planPushTags(_ tags: [ImagePushTags], policy: ImagePushPolicy) throws
    -> [Result<ImagePush, any Error>]
  {
    var targets: [Result<ImagePush, any Error>] = []
    var seen: Set<String> = []
    var imageStore: Result<[String: Value], Error>?
    var imageNames: Result<Set<String>, Error>?
    var defaultRegistry: Result<String, Error>?
    for (name, references) in tags {
      for rawTag in references {
        do {
          guard let tag = try ImageService.tags([rawTag], service: name, platform: nil).first
          else { continue }
          var reference = try Reference.parse(tag.reference)
          if reference.domain == nil {
            let registry = defaultRegistry ?? Result { try pushDefaultRegistry() }
            defaultRegistry = registry
            reference = try Reference.parse("\(registry.get())/\(tag.reference)")
            guard reference.domain != nil else {
              throw ComposeError("invalid Apple registry domain")
            }
          }
          reference.normalize()
          let destination = try OCIReference(reference.description)
          let endpoint = Reference.resolveDomain(domain: destination.domain)
          let key = "\(endpoint)/\(destination.repository):\(destination.identifier)"
          guard !seen.contains(key) else { continue }

          let store = imageStore ?? Result { try pushImageDescriptors() }
          imageStore = store
          let descriptors = try store.get()
          if let descriptor = descriptors[reference.description] ?? descriptors[tag.reference] {
            guard let digest = descriptor["digest"].string, !digest.isEmpty else {
              throw ComposeError("invalid image descriptor from container image list for \(tag)")
            }
            seen.insert(key)
            targets.append(
              .success(ImagePush(target: tag, destination: destination, descriptor: descriptor)))
          } else if policy == .ignoreMissing {
            let inventory =
              imageNames
              ?? Result {
                let names = try StoredImageConfig.imageNames(cli: cli)
                guard names.isSuperset(of: descriptors.keys) else {
                  throw ComposeError(
                    "Apple's local image inventory disagrees with container image list")
                }
                return names
              }
            imageNames = inventory
            let names = try inventory.get()
            guard !names.contains(reference.description), !names.contains(tag.reference) else {
              throw ComposeError("cannot read local image descriptor for \(tag.description)")
            }
            cli.skipped(.named(tag.reference), reason: "No local image")
          } else {
            throw ComposeError(
              "service \(name) has no usable local image \(tag.description) to push")
          }
        } catch {
          if error is CancellationError { throw error }
          if policy.ignoresFailures {
            cli.progressWarning(
              "pushing \(rawTag) failed: \(error)", resource: .named(rawTag),
              text: "Push failed")
          } else {
            targets.append(.failure(error))
          }
        }
      }
    }
    return targets
  }

  private func pushDefaultRegistry() throws -> String {
    let properties = try cli.json(["system", "property", "list", "--format", "json"])
    guard case .string(let domain) = properties["registry"]["domain"], !domain.isEmpty else {
      throw ComposeError("Apple container did not report its default registry domain")
    }
    return domain
  }

  private func pushImageDescriptors() throws -> [String: Value] {
    guard case .array(let images) = try cli.json(["image", "list", "--format", "json"]) else {
      throw ComposeError("expected a JSON array from container image list")
    }
    return Dictionary(
      images.compactMap { image in
        let config = image["configuration"]
        return config["name"].string.map { ($0, config["descriptor"]) }
      }, uniquingKeysWith: { first, _ in first })
  }

  private func pullOutcome(_ target: ImageTarget) -> ImagePullOutcome {
    do {
      try transfer("pull", target)
      return .pulled
    } catch {
      return .failed(error)
    }
  }

  private func transfer(_ operation: String, _ target: ImageTarget) throws {
    var arguments = ["image", operation]
    if let platform = target.platform { arguments += ["--platform", platform.description] }
    let quiet =
      options.has("quiet") && ["pull", "push", "build"].contains(options.command)
      || operation == "pull" && options.has("quiet-pull")
    if let progress = (quiet ? ProgressMode.quiet : cli.progressMode).appleProgress {
      arguments += ["--progress", progress]
    }
    arguments.append(target.reference)
    do {
      let resource: ProgressResource =
        operation == "pull" ? .image(target.reference) : .named(target.reference)
      try cli.run(arguments, operation == "pull" ? .pull : .push, resource)
    } catch let error as ComposeError where error.description.isEmpty && cli.progressMode != .json {
      throw ComposeError(
        "container image \(operation) failed for \(target.description)", code: error.code)
    }
  }

  func imageMetadata(_ reference: String) throws -> Value? {
    let output: String
    do {
      output = try cli.capture(["image", "inspect", reference])
    } catch {
      let expected = "image not found: \(reference)"
      let lines = String(describing: error).split(whereSeparator: \.isNewline)
      if let last = lines.last, last == "Error: \(expected)" || last == expected {
        return nil
      }
      throw error
    }
    let value: Value
    do {
      value = try Value.parseJSON(output)
    } catch {
      throw ComposeError("invalid JSON from container image inspect \(reference): \(error)")
    }
    guard case .array(let images) = value, images.count == 1, let image = images.first,
      let digest = image["configuration"]["descriptor"]["digest"].string, !digest.isEmpty,
      case .array = image["variants"]
    else {
      throw ComposeError("invalid image descriptor from container image inspect \(reference)")
    }
    return image
  }

  func mountedImageManifests(
    _ mounts: [ImageMount], prepared: [ImageTarget: String] = [:]
  ) throws -> [ImageTarget: String] {
    guard !cli.dryRun, !mounts.isEmpty else { return [:] }
    var inspected: [String: ImageInspection] = [:]
    var images: [ImageTarget: String] = [:]
    for mount in mounts {
      guard case .image(let target, _) = mount.source, images[target] == nil else { continue }
      guard
        let manifest = try prepared[target]
          ?? inspectImage(target.reference, cache: &inspected).manifest(for: target)
      else {
        throw ComposeError("image mount source \(target) is not available locally")
      }
      images[target] = manifest
    }
    return images
  }

  func localManifest(_ target: ImageTarget) throws -> String? {
    var inspected: [String: ImageInspection] = [:]
    return try inspectImage(target.reference, cache: &inspected).manifest(for: target)
  }

  func inspectImage(_ reference: String, cache: inout [String: ImageInspection]) throws
    -> ImageInspection
  {
    let key = try ImageTarget(reference, platform: nil).lookupKey
    if let prior = cache[key] { return prior }
    guard let image = try imageMetadata(reference),
      let digest = image["configuration"]["descriptor"]["digest"].string
    else {
      cache[key] = .missing
      return .missing
    }
    let variants = try image["variants"].array.map { variant in
      let platform = variant["platform"]
      guard let os = platform["os"].string, let arch = platform["architecture"].string else {
        throw ComposeError("invalid image platform from container image inspect \(reference)")
      }
      let selected = try ImagePlatform(
        [os, arch, platform["variant"].string].compactMap { $0 }.joined(separator: "/"))
      return (
        platform: selected, digest: variant["digest"].string, config: variant["config"]["config"]
      )
    }
    let result = ImageInspection.present(
      digest, reference: image["configuration"]["name"].string ?? reference, variants: variants)
    cache[key] = result
    return result
  }

  func localImage(_ reference: String) throws -> LocalImage? {
    var cache: [String: ImageInspection] = [:]
    guard case .present(let digest, let name, _) = try inspectImage(reference, cache: &cache) else {
      return nil
    }
    return LocalImage(reference: name, digest: digest)
  }
}

struct ImagePreparation {
  let digests: [String: String]
  let builtImages: Set<ImageTarget>
  let defaults: [String: ImageLaunchDefaults]
  let manifests: [ImageTarget: String]
  let platforms: [String: ImagePlatform]
}

struct ImageLaunchDefaults: Equatable {
  let volumes: [String]
  let definesHostname: Bool

  init(_ config: Value = .null) {
    volumes = config["Volumes"].object.keys.sorted()
    definesHostname = config["Env"].strings.contains { $0.hasPrefix("HOSTNAME=") }
  }
}

private enum ImageAction {
  case reuse
  case pull(canBuild: Bool, hasLocal: Bool)
  case build(LifecycleImageBuild)
}

private enum LifecycleImageBuild {
  case apple(ImageBuild)
  case buildx(String, ImageBuildTargets)

  var buildxService: String? {
    if case .buildx(let name, _) = self { return name }
    return nil
  }

  var outputs: [ImageTarget] {
    get throws {
      switch self {
      case .apple(let build): build.outputs
      case .buildx(_, let targets): try targets.outputs
      }
    }
  }
}

private struct ImageOutputs: Sendable {
  private var platforms: [String: Set<ImagePlatform?>] = [:]

  init(_ targets: some Sequence<ImageTarget>) {
    add(targets)
  }

  mutating func add(_ targets: some Sequence<ImageTarget>) {
    for target in targets {
      platforms[target.lookupKey, default: []].insert(target.platform)
    }
  }

  func hasReference(_ target: ImageTarget) -> Bool { platforms[target.lookupKey] != nil }

  func contains(_ target: ImageTarget, allowingBuilderDefault: Bool) -> Bool {
    guard let variants = platforms[target.lookupKey] else { return false }
    return target.platform == nil || variants.contains(target.platform)
      || (allowingBuilderDefault && variants.contains(nil))
  }
}

private enum ImagePullOutcome: Sendable {
  case pulled
  case failed(any Error)
}

enum ImageInspection {
  case missing
  case present(
    String, reference: String,
    variants: [(platform: ImagePlatform, digest: String?, config: Value)])

  var platforms: [ImagePlatform] {
    guard case .present(_, _, let variants) = self else { return [] }
    return variants.map(\.platform)
  }

  func launchTarget(_ target: ImageTarget) throws -> ImageTarget {
    if target.platform == nil, case .present(_, _, let variants) = self, variants.count == 1 {
      return try ImageTarget(target.reference, platform: variants[0].platform)
    }
    return try target.selected
  }

  func digest(for target: ImageTarget) -> String? {
    guard case .present(let digest, _, let variants) = self else { return nil }
    if let platform = target.platform, !variants.contains(where: { $0.platform == platform }) {
      return nil
    }
    return digest
  }

  func manifest(for target: ImageTarget) -> String? {
    guard case .present(_, _, let variants) = self else { return nil }
    return variants.first { $0.platform == target.platform }?.digest
  }

  func config(for target: ImageTarget) throws -> Value {
    guard case .present(_, _, let variants) = self else { return .null }
    let selected = try launchTarget(target)
    return variants.first { $0.platform == selected.platform }?.config ?? .null
  }
}

typealias ImagePushTags = (service: String, references: [String])

enum ImagePushPolicy: Sendable {
  case standard, ignoreMissing, ignoreFailures, publish

  var ignoresFailures: Bool { self == .ignoreFailures || self == .publish }
}

enum ImagePolicy: Equatable {
  case always, missing, never, build
  case scheduled(TimeInterval)

  static func lifecycleOverride(_ value: String) throws -> Self {
    guard ["always", "missing", "if_not_present", "never", "build"].contains(value) else {
      throw ComposeError("invalid pull policy '\(value)'")
    }
    return try Self(value)
  }

  init(_ policy: String, refreshAfter: Value = .null) throws {
    switch policy {
    case "always": self = .always
    case "missing", "if_not_present": self = .missing
    case "never": self = .never
    case "build": self = .build
    case "refresh":
      self = .scheduled(try durationSeconds(refreshAfter, fallback: 0))
    case "daily": self = .scheduled(24 * 3600)
    case "weekly": self = .scheduled(7 * 24 * 3600)
    case _
    where policy.wholeMatch(of: #/every_(?:[0-9]+(?:\.[0-9]+)?(?:ns|us|ms|s|m|h|d|w))+/#) != nil:
      self = .scheduled(
        try durationSeconds(.string(String(policy.dropFirst("every_".count))), fallback: 0))
    default:
      throw ComposeError("invalid pull policy '\(policy)'")
    }
  }

  init(_ service: Value, default fallback: String) throws {
    try self.init(
      service["pull_policy"].string ?? fallback, refreshAfter: service["pull_refresh_after"])
  }

  var dependent: Self { self == .build ? .missing : self }

  func shouldPull(_ target: ImageTarget, local: String?) -> Bool {
    switch self {
    case .always: return true
    case .missing: return local == nil
    case .never, .build: return false
    case .scheduled(let interval):
      guard let local else { return true }
      return !PullReceipt.isRecent(target, digest: local, interval: interval)
    }
  }
}

private struct PullReceipt: Codable {
  let imageDigest: String
  let pulled: Date

  private static func location(_ target: ImageTarget) -> URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/Application Support/container-compose/pulls", isDirectory: true
      )
      .appendingPathComponent(digest(target.description) + ".json")
  }

  static func isRecent(_ target: ImageTarget, digest: String, interval: TimeInterval) -> Bool {
    guard let data = try? Data(contentsOf: location(target)),
      let receipt = try? JSONDecoder().decode(Self.self, from: data), receipt.imageDigest == digest
    else { return false }
    let age = Date().timeIntervalSince(receipt.pulled)
    return age >= 0 && age < interval
  }

  static func record(_ target: ImageTarget, digest: String) {
    do {
      let contents = try JSONEncoder().encode(Self(imageDigest: digest, pulled: Date()))
      try RuntimeFile(location: location(target), contents: contents, mode: 0o600).install()
    } catch {
      warn("could not record pull time for \(target): \(error.localizedDescription)")
    }
  }
}
