import Darwin
import Foundation

struct ProviderEndpoint {
  static let hostAlias = "host.container.internal"

  let port: UInt16
  let host: String
  let upstreamPort: UInt16
  let local: Bool
  let wildcard: Bool

  init(_ message: String) throws {
    let address =
      #/(?<port>[0-9]{1,5})=(?:(?<host>[a-zA-Z0-9_.-]*)|\[(?<ipv6>[a-fA-F0-9:.]+)\]):(?<upstream>[0-9]{1,5})/#
    guard let match = message.wholeMatch(of: address),
      let port = UInt16(match.output.port), port > 0,
      let upstream = UInt16(match.output.upstream), upstream > 0
    else { throw ComposeError("invalid publish-endpoint message. Use PORT=HOST:PORT") }
    let host = String(match.output.host ?? match.output.ipv6 ?? "").lowercased()
    let ipv6 = match.output.ipv6 != nil
    var v6 = in6_addr()
    if ipv6 {
      guard inet_pton(AF_INET6, host, &v6) == 1 else {
        throw ComposeError("invalid IPv6 address in publish-endpoint")
      }
    } else if !host.isEmpty {
      let dnsLabel = #/(?<label>[a-z0-9](?:[a-z0-9_-]{0,61}[a-z0-9])?)/#
      let name = host.hasSuffix(".") ? host.dropLast() : host[...]
      guard name.utf8.count <= 253,
        name.split(separator: ".", omittingEmptySubsequences: false)
          .allSatisfy({ $0.wholeMatch(of: dnsLabel) != nil })
      else { throw ComposeError("invalid host in publish-endpoint") }
    }
    var v4 = in_addr()
    let isIPv4 = inet_pton(AF_INET, host, &v4) == 1
    let ipv4Value = UInt32(bigEndian: v4.s_addr)
    let ipv6Bytes = withUnsafeBytes(of: &v6) { Array($0) }
    let mapped =
      ipv6Bytes.prefix(10).allSatisfy { $0 == 0 } && ipv6Bytes[10] == 255 && ipv6Bytes[11] == 255
    wildcard =
      host.isEmpty || (isIPv4 && ipv4Value == 0) || (ipv6 && ipv6Bytes.allSatisfy { $0 == 0 })
    local =
      wildcard || host == "localhost" || host == "localhost."
      || (isIPv4 && ipv4Value >> 24 == 127) || (mapped && ipv6Bytes[12] == 127)
      || (ipv6 && ipv6Bytes.dropLast().allSatisfy { $0 == 0 } && ipv6Bytes.last == 1)
    self.port = port
    self.host = host
    upstreamPort = upstream
  }

  var message: String {
    let host = host.contains(":") ? "[\(host)]" : host
    return "\(port)=\(host):\(upstreamPort)"
  }

  var hostname: Bool {
    var address = in_addr()
    return !host.contains(":") && inet_pton(AF_INET, host, &address) != 1
  }

  func route(gateway: String?) -> String {
    "\(port)=\(target(gateway: gateway))"
  }

  func target(gateway: String?) -> String {
    let host =
      if usesHostAlias(gateway: gateway) {
        Self.hostAlias
      } else if wildcard, let gateway {
        gateway
      } else {
        self.host
      }
    let target = host.contains(":") ? "[\(host)]" : host
    return "\(target):\(upstreamPort)"
  }

  func usesHostAlias(gateway: String?) -> Bool {
    local && (!wildcard || gateway == nil)
  }
}

extension Label {
  static let relay = "com.docker.compose.relay"
  static let relayNetwork = "com.docker.compose.relay-network"
}

extension ContainerRecord {
  var providerRelay: Bool { labels[Label.relay]?.isEmpty == false }
}

struct ProviderRelay {
  let project: Project
  let cli: AppleCLI
  let service: String

  private var linkName: String {
    "compose-relay-" + String(digest(project.name + "\0" + service).prefix(32))
  }

  func info(create: Bool, onCreate: () -> Void) throws -> Data {
    let network = try link(create: create, onCreate: onCreate)
    let names: [Value] =
      network.map { record in
        var name: Value = ["name": .string(record.id)]
        if let gateway = gateway(for: record) { name["gateway"] = .string(gateway) }
        return [name]
      } ?? []
    let config: Value = ["networks": .array(names)]
    return Data((try config.json() + "\n").utf8)
  }

  private func gateway(for network: ResourceRecord) -> String? {
    guard let value = network.raw["status"]["ipv4Gateway"].string, !value.utf8.contains(0)
    else { return nil }
    var address = in_addr()
    return inet_pton(AF_INET, value, &address) == 1 ? value : nil
  }

  private func link(create: Bool = false, onCreate: () -> Void = {}) throws -> ResourceRecord? {
    if #unavailable(macOS 26) { return nil }
    let candidate = try cli.resources("network").first { $0.id == linkName }
    if let candidate {
      if owns(candidate) { return candidate }
      if create {
        throw ComposeError("provider relay network \(linkName) belongs to another service")
      }
      return nil
    }
    guard create, !cli.dryRun else { return nil }
    try cli.run(
      [
        "network", "create", "--internal", "--label", "\(Label.project)=\(project.name)",
        "--label", "\(Label.service)=\(service)", "--label", "\(Label.relayNetwork)=true", linkName,
      ], .create, .network(linkName))
    onCreate()
    guard let network = try cli.resources("network").first(where: owns) else {
      throw ComposeError("could not verify creation of provider relay network \(linkName)")
    }
    return network
  }

  func removeLink(removing: [ContainerRecord] = []) throws {
    guard let network = try link() else { return }
    let removed = Set(removing.map(\.id))
    let attached = try cli.inventory().contains { record in
      (!cli.dryRun || !removed.contains(record.id))
        && record.raw["configuration"]["networks"].array.contains {
          $0["network"].string == network.id
        }
    }
    guard !attached else {
      throw ComposeError("provider relay network \(network.id) is still in use")
    }
    guard let current = try link(), current.raw["configuration"] == network.raw["configuration"]
    else { throw ComposeError("provider relay network \(network.id) changed during teardown") }
    try cli.run(["network", "delete", "--", network.id], .remove, .network(network.id))
  }

  static func removeUntrackedLinks(
    project: Project, cli: AppleCLI, excluding selected: Set<String>, removing: [ContainerRecord]
  ) throws {
    guard #available(macOS 26, *) else { return }
    let links = try cli.resources("network").filter {
      $0.labels[Label.project] == project.name && $0.labels[Label.relayNetwork] == "true"
    }
    for network in links {
      guard let service = network.labels[Label.service], !selected.contains(service) else {
        continue
      }
      let relay = ProviderRelay(project: project, cli: cli, service: service)
      if relay.owns(network) { try relay.removeLink(removing: removing) }
    }
  }

  private func owns(_ network: ResourceRecord) -> Bool {
    network.id == linkName && network.labels[Label.project] == project.name
      && network.labels[Label.service] == service && network.labels[Label.relayNetwork] == "true"
      && network.raw["configuration"]["mode"] == "hostOnly"
  }

  func definition(for endpoints: [UInt16: ProviderEndpoint]) throws -> (
    Project, String, ProviderRelaySetup?
  ) {
    guard #available(macOS 26, *) else {
      throw ComposeError("provider relays need macOS 26 or newer")
    }
    let link = try link()
    let gateway = link.flatMap(gateway(for:))
    let endpoints = endpoints.values.sorted { $0.port < $1.port }
    let local = endpoints.contains { $0.usesHostAlias(gateway: gateway) }
    let imageOverride = project.relayImage
    let privateSockets = local && imageOverride == nil
    if local && !privateSockets { warnIfHostAliasIsUnregistered() }
    let routes = endpoints.map { $0.route(gateway: gateway) }.joined(separator: ",")
    let stockImage = imageOverride.flatMap { $0.isEmpty ? nil : $0 } ?? "docker/compose-relay:v1"
    let image = privateSockets ? ProviderRelaySetup.image : stockImage
    guard (try? ImageTarget(image, platform: nil)) != nil else {
      throw ComposeError("COMPOSE_RELAY_IMAGE must be a valid image reference")
    }
    var definition = project
    let consumers = project.services.values.filter { !$0["depends_on"][service].isNull }
    var networks = Set(consumers.flatMap { $0["networks"].object.keys })
    if networks.isEmpty && !definition.model["networks"]["default"].isNull {
      networks.insert("default")
    }
    if let link {
      networks.insert(link.id)
      definition.model["networks"][link.id] = ["name": .string(link.id), "external": true]
    }
    definition.model["services"][service] = [
      "image": .string(image), "environment": ["RELAY_ROUTES": .string(routes)],
      "networks": .object(Dictionary(uniqueKeysWithValues: networks.map { ($0, [:]) })),
      "read_only": true,
    ]
    if networks.isEmpty {
      definition.model["services"][service]["network_mode"] = "none"
    }
    var setup: ProviderRelaySetup?
    if privateSockets {
      let names = Set(networks.map(definition.networkName))
      let needsDNS = endpoints.contains { !$0.usesHostAlias(gateway: gateway) && $0.hostname }
      let addresses =
        try needsDNS
        ? cli.resources("network").compactMap { record in
          names.contains(record.id) ? self.gateway(for: record) : nil
        }.sorted() : []
      setup = ProviderRelaySetup(endpoints: endpoints, gateway: gateway, addresses: addresses)
      definition.model["services"][service]["environment"] = [:]
      definition.model["services"][service]["entrypoint"] = ["/usr/sbin/nginx"]
      definition.model["services"][service]["command"] = [
        "-c", .string(ProviderRelaySetup.configPath),
      ]
      definition.model["services"][service]["tmpfs"] = ["/tmp"]
      definition.model["services"][service]["cap_drop"] = ["ALL"]
      definition.model["services"][service]["cap_add"] = ["NET_BIND_SERVICE"]
      definition.model["services"][service]["mem_limit"] = .int(256 * 1024 * 1024)
      definition.model["services"][service]["x-apple-relay-endpoints"] =
        .array(endpoints.map { .string($0.message) })
      definition.model["services"][service]["x-apple-relay-config"] = .string(setup?.config ?? "")
    }
    return (definition, image, setup)
  }

  private func warnIfHostAliasIsUnregistered() {
    guard case .array(let domains) = try? cli.json(["system", "dns", "list", "--format", "json"]),
      domains.allSatisfy({ $0.string != nil })
    else { return }
    let alias = ProviderEndpoint.hostAlias
    guard
      !domains.contains(where: {
        let domain = $0.string?.lowercased()
        return domain == alias || domain == alias + "."
      })
    else { return }
    let message =
      "provider \(service) publishes a host-local endpoint, but Apple Container has no registered \(alias) DNS domain. Configure Apple Container host access or have the provider publish an address the relay can reach."
    cli.progressWarning(message, resource: .service(service), text: message)
  }
}

extension Engine {
  func reconcileProviderRelay(_ name: String, result: ProviderResult) throws {
    guard !cli.dryRun else { return }
    let relay = ProviderRelay(project: project, cli: cli, service: name)
    let existing = try records([name]).filter(\.providerRelay)
    if result.endpoints.isEmpty {
      let stops = try stopPlans(existing)
      for record in existing { try removeContainer(record, stop: stops[record.id]) }
      try relay.removeLink()
      return
    }

    let (definition, image, setup) = try relay.definition(for: result.endpoints)
    let engine = Engine(project: definition, options: options, cli: cli)
    let identity = try definition.serviceHash(name)
    let id = project.containerName(name, index: 1)
    var retained = existing.first { $0.id == id && $0.labels[Label.relay] == identity }
    if setup != nil, let candidate = retained {
      let runtime = try? ProviderRelayRuntime.load(project: project.name, id: id)
      if (try? runtime?.owns(candidate)) != true || runtime?.matchesImage(candidate) != true
        || (candidate.running && runtime?.live() != true)
      {
        retained = nil
      }
    }
    let stale = existing.filter { $0.id != retained?.id }
    let occupied = try cli.inventory().contains { record in
      record.id == id && !existing.contains(where: { $0.isSameContainer(as: record) })
    }
    guard !occupied else { throw ComposeError("provider relay name \(id) is already in use") }

    if retained == nil {
      let launch = try engine.containerLaunch(service: name, index: 1, name: id)
      let reference: String
      if let setup {
        reference = try setup.imageReference(in: self)
      } else {
        if try imageMetadata(image) == nil {
          try cli.run(["image", "pull", image], .pull, .image(image))
        }
        reference = image
      }
      try engine.ensureResources(for: [name])
      let stops = try stopPlans(stale)
      for record in stale { try removeContainer(record, stop: stops[record.id]) }
      var arguments = launch.arguments
      arguments.insert(contentsOf: ["--label", "\(Label.relay)=\(identity)"], at: 1)
      try engine.installRuntimeFiles(launch, id: id)
      do {
        if let setup {
          let runtime = ProviderRelayRuntime(
            project: project.name, service: name, id: id, relay: identity, setup: setup)
          try runtime.install(setup)
          let worker =
            try ["--label", "\(Label.relayWorker)=\(runtime.identity)"] + runtime.mounts()
          arguments.insert(contentsOf: worker, at: 1)
          if let index = arguments.firstIndex(of: image) { arguments[index] = reference }
          var created: ContainerRecord?
          do {
            try runtime.start(in: engine) {
              try cli.run(arguments, .create, .container(id))
              created = try records([name]).first { $0.id == id }
              guard let created, try runtime.owns(created), runtime.matchesImage(created) else {
                throw ComposeError("could not verify private provider relay \(id)")
              }
            }
          } catch {
            if let current = try? records([name]).first(where: { $0.id == id }),
              (try? runtime.owns(current)) == true,
              created == nil || created?.isSameContainer(as: current) == true
            {
              try? removeContainer(current, stop: try stopPlans([current])[id])
            }
            throw error
          }
        } else {
          try cli.run(arguments, .create, .container(id))
        }
      } catch {
        if (try? cli.inventory().contains(where: { $0.id == id })) == false {
          if setup != nil {
            (try? ProviderRelayRuntime.load(project: project.name, id: id))?.discard()
          }
          discardRuntimeFiles(id)
        }
        throw error
      }
    }
    guard let observed = try records([name]).first(where: { $0.id == id }),
      observed.labels[Label.relay] == identity,
      retained == nil || retained?.isSameContainer(as: observed) == true
    else {
      throw ComposeError("could not verify provider relay \(id)")
    }
    if retained == nil { project.recordEvent("create", for: observed) }
    if !observed.running {
      if setup == nil {
        try engine.startContainer(id, service: name, selected: [name])
      } else if retained != nil {
        try engine.startExistingProviderRelay(observed)
      } else {
        throw ComposeError(
          "private provider relay \(id) exited during startup. Check container logs \(id)")
      }
    }
    try refreshHosts()
  }
}
