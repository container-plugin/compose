struct LocalImage: Hashable {
  let reference: String
  let digest: String
}

extension Engine {
  func imagesToRemove(selected: Set<String>, includeOrphans: Bool) throws -> [LocalImage] {
    guard let mode = options.value("rmi") else { return [] }
    guard case .array(let images) = try cli.json(["image", "list", "--format", "json"]) else {
      throw ComposeError("expected a JSON array from container image list")
    }

    var named = Set<LocalImage>()
    var retained = Set<LocalImage>()
    for (service, config) in project.services.merging(
      project.disabledServices, uniquingKeysWith: { active, _ in active })
    {
      let included = selected.contains(service)
      guard !included || mode == "all", let reference = config["image"].string else { continue }
      _ = try ImageTarget(reference, platform: nil)
      guard let image = try localImage(reference) else { continue }
      if included { named.insert(image) } else { retained.insert(image) }
    }

    var result = Set<LocalImage>()
    for image in images {
      let config = image["configuration"]
      guard let reference = config["name"].string,
        let digest = config["descriptor"]["digest"].string,
        !digest.isEmpty, case .array(let variants) = image["variants"]
      else { throw ComposeError("invalid descriptor from container image list") }
      let local = LocalImage(reference: reference, digest: digest)
      guard !retained.contains(local) else { continue }
      let labels = variants.filter { $0["platform"]["os"] != "unknown" }.map {
        $0["config"]["config"]["Labels"]
      }
      guard let first = labels.first else { continue }
      let owner = first[Label.project]
      let service = first[Label.service]
      guard labels.allSatisfy({ $0[Label.project] == owner && $0[Label.service] == service }) else {
        continue
      }
      if owner.isNull && service.isNull {
        guard named.contains(local) else { continue }
      } else {
        guard owner.string == project.name, let key = service.string, !key.isEmpty,
          project.disabledServices[key] == nil,
          selected.contains(key) || (includeOrphans && project.services[key] == nil)
        else { continue }
      }
      _ = try ImageTarget(reference, platform: nil)
      result.insert(local)
    }
    return result.sorted { $0.reference < $1.reference }
  }

  func removeImages(_ images: [LocalImage], removing containers: [ContainerRecord]) throws {
    let simulated = cli.dryRun ? Set(containers.map(\.id)) : []
    for image in images {
      if let consumer = try cli.inventory().first(where: {
        !simulated.contains($0.id)
          && ($0.image == image.reference || $0.imageDigest == image.digest)
      }) {
        warn("keeping image \(image.reference) used by container \(consumer.id)")
        continue
      }
      guard let current = try localImage(image.reference) else { continue }
      guard current == image else {
        throw ComposeError(
          "image \(image.reference) changed during teardown. Keeping the new image")
      }
      try cli.run(["image", "delete", "--", image.reference], .remove, .image(image.reference))
    }
  }
}
