import Foundation

struct AnonymousVolume: Sendable {
  let name = UUID().uuidString.lowercased()
  let labels: [String: String]

  init(labels: Value) throws {
    self.labels = labels.object.compactMapValues(\.string)
    for (key, value) in self.labels {
      guard !key.isEmpty, !key.contains("="), !key.utf8.contains(0), !value.utf8.contains(0),
        !key.hasPrefix("com.docker.compose."), key != "com.apple.container.resource.anonymous"
      else { throw ComposeError("invalid or reserved anonymous volume label '\(key)'") }
    }
  }
}

extension Engine {
  func createAnonymousVolumes(_ volumes: [AnonymousVolume], initRunID: String? = nil) throws
    -> [String]
  {
    var created: [String] = []
    do {
      for volume in volumes {
        var arguments = [
          "volume", "create", "--label", "com.apple.container.resource.anonymous",
          "--label", "\(Label.project)=\(project.name)",
        ]
        if let initRunID { arguments += ["--label", "\(Label.runID)=\(initRunID)"] }
        for (key, value) in volume.labels.sorted(by: { $0.key < $1.key }) {
          arguments += ["--label", "\(key)=\(value)"]
        }
        if initRunID != nil { created.append(volume.name) }
        try cli.run(arguments + [volume.name], .create, .volume(volume.name))
        if initRunID == nil { created.append(volume.name) }
      }
      return created
    } catch {
      discardUnusedAnonymousVolumes(created, initRunID: initRunID)
      throw error
    }
  }

  func discardUnusedAnonymousVolumes(_ volumes: [String], initRunID: String? = nil) {
    guard !cli.dryRun, !volumes.isEmpty else { return }
    let cli = cli.boundedControl()
    let inventory: [ContainerRecord]
    let current: [ResourceRecord]
    do {
      let deadline = DispatchTime.now() + .seconds(5)
      let poll = DispatchSemaphore(value: 0)
      func checkDeadline() throws {
        guard .now() < deadline else {
          throw ComposeError("timed out waiting for container and volume inventory")
        }
      }
      while true {
        do {
          let containers = try cli.supervisionInventory(check: checkDeadline)
          current = try cli.resources("volume", check: checkDeadline)
          inventory = containers
          break
        } catch {
          guard .now() < deadline else { throw error }
          _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(100)))
        }
      }
    } catch {
      warn("cannot check anonymous volumes for removal: \(error.localizedDescription)")
      return
    }
    let attached = Set(inventory.flatMap { LaunchResources($0).volumes.keys })
    for volume in volumes
    where !attached.contains(volume)
      && current.contains(where: {
        $0.id == volume && $0.labels[Label.project] == project.name
          && $0.labels[Label.runID] == initRunID
          && $0.labels["com.apple.container.resource.anonymous"] != nil
      })
    {
      do { try cli.run(["volume", "delete", "--", volume], .remove, .volume(volume)) } catch {
        warn("cannot remove anonymous volume \(volume): \(error)")
      }
    }
  }
}
