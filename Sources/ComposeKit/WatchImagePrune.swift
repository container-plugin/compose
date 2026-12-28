import Foundation

extension Engine {
  func withWatchImagePrune(_ service: String, rebuilding: () throws -> Void) throws {
    guard !cli.dryRun else {
      try rebuilding()
      return
    }

    var retained: WatchImageRetention?
    defer {
      if let retained {
        do {
          let cleanup = Engine(
            project: project, options: options, cli: cli.boundedControl())
          try cleanup.releaseWatchImage(retained, service: service)
        } catch {
          warn("watch image cleanup for \(service) failed: \(error.localizedDescription)")
        }
      }
    }
    do {
      let primary = try ImageService(service, project: project).target.reference
      if let image = try ownedWatchImage(primary, service: service) {
        let reference =
          "compose-watch.invalid/\(digest(project.name)):\(UUID().uuidString.lowercased())"
        guard try imageMetadata(reference) == nil else {
          throw ComposeError("temporary watch image reference already exists: \(reference)")
        }
        retained = WatchImageRetention(previous: image, temporary: reference)
        _ = try cli.capture(["image", "tag", "--", image.local.reference, reference])
      }
    } catch let error as CancellationError {
      throw error
    } catch {
      warn("watch could not retain the former image for \(service): \(error.localizedDescription)")
    }
    try rebuilding()
  }

  private func ownedWatchImage(_ reference: String, service: String) throws -> WatchOwnedImage? {
    guard let image = try imageMetadata(reference) else { return nil }
    guard let name = image["configuration"]["name"].string,
      let digest = image["configuration"]["descriptor"]["digest"].string
    else { throw ComposeError("invalid descriptor from container image inspect \(reference)") }
    _ = try ImageTarget(name, platform: nil)
    let variants = image["variants"].array.filter {
      $0["platform"]["os"] != "unknown" || $0["platform"]["architecture"] != "unknown"
    }
    guard !variants.isEmpty,
      variants.allSatisfy({
        let labels = $0["config"]["config"]["Labels"]
        return labels[Label.project].string == project.name
          && labels[Label.service].string == service
      })
    else { return nil }
    return WatchOwnedImage(
      local: LocalImage(reference: name, digest: digest),
      digests: Set(variants.compactMap { $0["digest"].string }).union([digest]))
  }

  private func releaseWatchImage(_ retained: WatchImageRetention, service: String) throws {
    guard try imageMetadata(retained.temporary) != nil else { return }
    let containers = try cli.inventory()
    if containers.contains(where: { $0.image == retained.temporary }) {
      warn("keeping temporary watch image \(retained.temporary) because a container references it")
      return
    }
    let needsRetention = containers.contains { container in
      guard let digest = container.imageDigest, !digest.isEmpty else { return true }
      return retained.previous.digests.contains(digest)
    }
    if needsRetention {
      guard case .array(let images) = try cli.json(["image", "list", "--format", "json"]) else {
        throw ComposeError("expected a JSON array from container image list")
      }
      let retainedElsewhere = images.contains {
        let configuration = $0["configuration"]
        guard let name = configuration["name"].string, name != retained.temporary,
          (try? ImageTarget(name, platform: nil)) != nil
        else { return false }
        return configuration["descriptor"]["digest"].string == retained.previous.local.digest
      }
      guard retainedElsewhere else {
        warn("keeping temporary watch image \(retained.temporary) because a container may use it")
        return
      }
    }
    let expected = LocalImage(reference: retained.temporary, digest: retained.previous.local.digest)
    guard try ownedWatchImage(retained.temporary, service: service)?.local == expected else {
      throw ComposeError("temporary watch image \(retained.temporary) changed during rebuild")
    }
    _ = try cli.capture(["image", "delete", "--", retained.temporary])
  }
}

private struct WatchOwnedImage {
  let local: LocalImage
  let digests: Set<String>
}

private struct WatchImageRetention {
  let previous: WatchOwnedImage
  let temporary: String
}
