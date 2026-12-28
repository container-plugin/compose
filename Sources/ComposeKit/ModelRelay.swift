import Foundation

extension Label {
  static let modelRelay = "com.docker.compose.apple.model-relay"
  static let modelOwner = "com.docker.compose.apple.model-owner"
}

struct ModelRelay: Sendable {
  static let hostname = "model-runner.container.internal"

  let project: String
  let consumer: String
  let endpoint: ProviderEndpoint
  let owner: String
  var id: String { "cc-model-" + owner.prefix(32) }

  init(project: String, consumer: String, route: String) throws {
    guard #available(macOS 26, *) else {
      throw ComposeError("Mac loopback model endpoints need macOS 26 or newer")
    }
    let endpoint = try ProviderEndpoint(route)
    guard endpoint.local, !endpoint.wildcard, endpoint.port == endpoint.upstreamPort else {
      throw ComposeError("invalid private model relay route for \(consumer)")
    }
    self.project = project
    self.consumer = consumer
    self.endpoint = endpoint
    owner = Self.owner(project: project, consumer: consumer, route: route)
  }

  static func owner(project: String, consumer: String, route: String) -> String {
    digest([project, consumer, route].joined(separator: "\0"))
  }

  private static func receipt(project: String, consumer: String) -> URL {
    Project.runtimeFiles(project: project, id: consumer).appendingPathComponent("model-route")
  }

  static func load(project: String, consumer: String) throws -> Self? {
    let file = receipt(project: project, consumer: consumer)
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    return try Self(
      project: project, consumer: consumer, route: String(contentsOf: file, encoding: .utf8))
  }

  func install(in engine: Engine, start: Bool) throws {
    try RuntimeFile(
      location: Self.receipt(project: project, consumer: consumer),
      contents: Data(endpoint.message.utf8), mode: 0o600
    ).install()
    if try network(engine.cli) == nil {
      try engine.cli.run(
        ["network", "create", "--internal", "--label", "\(Label.modelOwner)=\(owner)", id],
        .create, .network(id))
    }
    guard try network(engine.cli) != nil else {
      throw ComposeError("could not create private model network for \(consumer)")
    }
    if start { try ensureRunning(in: engine) }
  }

  private func network(_ cli: AppleCLI) throws -> ResourceRecord? {
    guard let link = try cli.resources("network").first(where: { $0.id == id }) else { return nil }
    guard link.labels[Label.modelOwner] == owner, link.raw["configuration"]["mode"] == "hostOnly"
    else { throw ComposeError("model network \(id) is owned by another workload") }
    return link
  }

  private func attached(_ record: ContainerRecord) -> Bool {
    record.raw["configuration"]["networks"].array.contains { $0["network"].string == id }
  }

  private func verifiedRuntime(_ record: ContainerRecord) throws -> ProviderRelayRuntime {
    guard record.labels[Label.modelOwner] == owner, attached(record),
      let runtime = try? ProviderRelayRuntime.load(project: project, id: id),
      try runtime.owns(record)
    else { throw ComposeError("private model relay name \(id) is already in use") }
    return runtime
  }

  func ensureRunning(in engine: Engine) throws {
    let cli = engine.cli
    let inventory = try cli.inventory()
    guard try network(cli) != nil,
      !inventory.contains(where: {
        attached($0) && $0.id != id
          && ($0.id != consumer || $0.project != project
            || $0.labels[Label.modelRelay] != id)
      })
    else { throw ComposeError("private model network \(id) is missing or in use") }
    if let current = inventory.first(where: { $0.id == id }) {
      let runtime = try verifiedRuntime(current)
      if current.running, runtime.live() { return }
      try removeWorker(current, in: engine)
    }
    let setup = ProviderRelaySetup(endpoints: [endpoint], gateway: nil, addresses: [])
    let image = try setup.imageReference(in: engine)
    let runtime = ProviderRelayRuntime(
      project: project, service: consumer, id: id, relay: owner, setup: setup)
    try runtime.install(setup)
    do {
      let arguments =
        try [
          "create", "--name", id, "--network", id, "--no-dns", "--read-only", "--tmpfs", "/tmp",
          "--cap-drop", "ALL", "--cap-add", "CAP_NET_BIND_SERVICE", "--memory", "256M",
          "--label", "\(Label.modelOwner)=\(owner)", "--label", "\(Label.relay)=\(owner)",
          "--label", "\(Label.relayWorker)=\(runtime.identity)",
        ] + runtime.mounts() + [
          "--entrypoint", "/usr/sbin/nginx", image, "-c", ProviderRelaySetup.configPath,
        ]
      try runtime.start(in: engine) {
        try cli.run(arguments, .create, .container(id))
      }
    } catch {
      if let observed = try? cli.inventory() {
        if let record = observed.first(where: { $0.id == id }) {
          try? removeWorker(record, in: engine)
        } else {
          runtime.discard()
          engine.discardRuntimeFiles(id)
        }
      }
      throw error
    }
  }

  private func removeWorker(_ record: ContainerRecord, in engine: Engine) throws {
    _ = try verifiedRuntime(record)
    try engine.removeContainer(record, stop: try engine.stopPlans([record])[id])
  }

  func release(in engine: Engine, deleteNetwork: Bool) throws {
    let cli = engine.cli
    let inventory = try cli.inventory()
    if let current = inventory.first(where: { $0.id == id }) {
      try removeWorker(current, in: engine)
    } else if let runtime = try? ProviderRelayRuntime.load(project: project, id: id),
      runtime.relay == owner
    {
      runtime.discard()
      engine.discardRuntimeFiles(id)
    }
    guard deleteNetwork, try network(cli) != nil else { return }
    guard try !cli.inventory().contains(where: attached) else {
      throw ComposeError("private model network \(id) is still in use")
    }
    try cli.run(["network", "delete", "--", id], .remove, .network(id))
  }
}

extension Engine {
  func releaseFinishedModelRelay(_ record: ContainerRecord) {
    do {
      try modelRelay(for: record)?.release(in: self, deleteNetwork: false)
    } catch {
      warn("cannot stop the model relay for \(record.id): \(error.localizedDescription)")
    }
  }

  func modelRelay(for record: ContainerRecord) throws -> ModelRelay? {
    guard !cli.dryRun, let expected = record.labels[Label.modelRelay] else { return nil }
    guard let relay = try ModelRelay.load(project: project.name, consumer: record.id),
      relay.id == expected, record.project == project.name
    else { throw ComposeError("model route changed for \(record.id). Run up --force-recreate") }
    return relay
  }
}
