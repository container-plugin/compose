import ContainerPersistence
import ContainerizationExtras
import Darwin
import Foundation

struct BridgeHostBinding {
  static let option = "com.docker.network.bridge.host_binding_ipv4"
  let address: String

  init?(_ entry: Value, name: String) throws {
    guard (entry["driver"].string ?? "bridge") == "bridge",
      let value = entry["driver_opts"].object[Self.option]
    else { return nil }
    var parsed = in_addr()
    guard let address = value.string, !address.contains("\0"),
      inet_pton(AF_INET, address, &parsed) == 1
    else {
      throw ComposeError("network \(name): \(Self.option) must be an IPv4 address")
    }
    self.address = address
  }
}

struct NetworkAttachments {
  static let interfaceNameOption = "com.docker.network.endpoint.ifname"

  static func interfaceRequest(in endpoint: Value) -> (name: String, field: String)? {
    if let name = endpoint["interface_name"].string, !name.isEmpty {
      return (name, "interface_name")
    }
    return endpoint["driver_opts"][interfaceNameOption].string.map {
      ($0, "driver_opts.\(interfaceNameOption)")
    }
  }

  let keys: [String]
  let gateways: [String]
  let macNetwork: String?

  init(_ config: Value, networks: Value) throws {
    let endpoints = config["networks"]
    let priority = endpoints.object.keys.sorted { left, right in
      let a = endpoints[left]["priority"].int ?? 0
      let b = endpoints[right]["priority"].int ?? 0
      return a == b ? left < right : a > b
    }
    macNetwork = priority.first
    func rank(_ key: String) -> (Int, Int) {
      (networks[key]["internal"].bool == true ? 0 : 1, endpoints[key]["gw_priority"].int ?? 0)
    }
    let sorted = priority.sorted { rank($0) > rank($1) }
    var pinned: [Int: String] = [:]
    var automatic: [String] = []
    for key in sorted {
      guard let (name, field) = Self.interfaceRequest(in: endpoints[key]) else {
        automatic.append(key)
        continue
      }
      guard let index = Int(name.dropFirst(3)), sorted.indices.contains(index),
        name == "eth\(index)"
      else {
        throw ComposeError(
          "networks.\(key).\(field) '\(name)' cannot be assigned by Apple Linux with \(sorted.count) network attachments"
        )
      }
      if let previous = pinned[index] {
        throw ComposeError("networks \(key) and \(previous) both request interface_name \(name)")
      }
      pinned[index] = key
    }

    // Apple assigns ethN in attachment order and installs the default route on eth0.
    var remaining = automatic.makeIterator()
    keys = sorted.indices.compactMap { pinned[$0] ?? remaining.next() }
    guard let preferred = sorted.first else {
      gateways = []
      return
    }
    let candidates = pinned[0].map { [$0] } ?? automatic
    gateways = Array(candidates.prefix { rank($0) == rank(preferred) })
    guard !gateways.isEmpty else {
      throw ComposeError(
        "interface_name conflicts with the default gateway. Assign eth0 to a network with the highest eligible gw_priority"
      )
    }
  }
}

extension Project {
  func networkName(_ key: String) -> String {
    let entry = model["networks"][key]
    if entry["external"].bool == true { return entry["name"].string ?? key }
    if let explicit = entry["name"].string { return shortenedNetworkNames[key] ?? explicit }
    let logical = "\(name)_\(key)"
    guard key.wholeMatch(of: #/[A-Za-z0-9._-]+/#) != nil else { return logical }
    return GeneratedName.shorten(
      logical.lowercased(), separator: "_", identity: name + "\0" + key,
      forceDigest: !Self.validNetworkName(logical))
  }

  static func validNetworkName(_ name: String) -> Bool {
    name != "none" && name.wholeMatch(of: #/[a-z0-9](?:[a-z0-9._-]{0,61}[a-z0-9])?/#) != nil
  }

  private static let volumeNameLimit = 255

  func volumeName(_ key: String) -> String {
    let entry = model["volumes"][key]
    if entry["external"].bool == true { return entry["name"].string ?? key }
    if let explicit = entry["name"].string { return shortenedVolumeNames[key] ?? explicit }
    let logical = "\(name)_\(key)"
    guard Self.volumeNameHasValidCharacters(logical) else { return logical }
    return GeneratedName.shorten(
      logical, separator: "_", identity: name + "\0" + key, maxBytes: Self.volumeNameLimit)
  }

  static func validVolumeName(_ name: String) -> Bool {
    name.utf8.count <= volumeNameLimit && volumeNameHasValidCharacters(name)
  }

  private static func volumeNameHasValidCharacters(_ name: String) -> Bool {
    name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*/#) != nil
  }

  func resourceLabels(kind: String, key: String, entry: Value) throws -> [String: String] {
    var labels = entry["labels"].object.compactMapValues(\.string)
    for (label, value) in labels.sorted(by: { $0.key < $1.key }) {
      guard !label.hasPrefix("com.docker.compose."), !label.isEmpty, !label.contains("="),
        !label.contains("\0"), !value.contains("\0")
      else { throw ComposeError("invalid or reserved label on \(kind) \(key)") }
      if kind == "network" {
        let pattern = #/[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:[.\/][a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*/#
        guard label.count <= 128, label.wholeMatch(of: pattern) != nil else {
          throw ComposeError("invalid Apple network label key '\(label)' on \(key)")
        }
        guard "\(label)=\(value)".count <= 4096 else {
          throw ComposeError("Apple network label '\(label)' on \(key) exceeds 4096 characters")
        }
      }
    }
    labels[Label.project] = name
    labels[kind == "network" ? Label.network : Label.volume] = key
    labels[Label.hash] = try resourceHash(kind: kind, entry: entry)
    return labels
  }

  func resourceHash(kind: String, entry: Value) throws -> String {
    if kind == "volume" { return try ConfigHash.volume(entry) }
    return digest(try Value.object(entry.object.filter { !$0.key.hasPrefix("x-") }).json())
  }

  static let bridgeMTUOption = "com.docker.network.driver.mtu"

  static func bridgeMTU(_ entry: Value, name: String) throws -> UInt16? {
    guard let raw = entry["driver_opts"][bridgeMTUOption].string else { return nil }
    guard let mtu = UInt16(raw), (1280...1500).contains(mtu) else {
      throw ComposeError("network \(name): \(bridgeMTUOption) must be between 1280 and 1500")
    }
    return mtu
  }

  func defaultHostBinding(for config: Value) throws -> BridgeHostBinding? {
    let networks = model["networks"]
    let keys = try NetworkAttachments(config, networks: networks).gateways
    guard let first = keys.first else { return nil }
    let binding = try BridgeHostBinding(networks[first], name: networkName(first))
    for key in keys.dropFirst() {
      let other = try BridgeHostBinding(networks[key], name: networkName(key))
      guard (other?.address ?? "0.0.0.0") == (binding?.address ?? "0.0.0.0") else {
        throw ComposeError(
          "networks \(networkName(first)) and \(networkName(key)) have conflicting default port bindings. Set a host IP or choose a gateway with gw_priority"
        )
      }
    }
    return binding
  }

}

struct ProjectResourcePlan {
  struct Replacement {
    let kind: String
    let observed: ResourceRecord
    let ipv4Subnet: CIDRv4?
    let create: () throws -> Void
  }

  var creates: [() throws -> Void] = []
  var replacements: [Replacement] = []
  var renamedNetworks: [(key: String, observed: ResourceRecord)] = []
  var consumers = Set<String>()

  func createMissing() throws {
    for create in creates { try create() }
  }
}

extension ContainerRecord {
  func usesResource(_ kind: String, named name: String) -> Bool {
    let configuration = raw["configuration"]
    if kind == "network" {
      return configuration["networks"].array.contains { $0["network"].string == name }
    }
    return configuration["mounts"].array.contains { volumeName(for: $0) == name }
  }
}

extension Engine {
  func resourceInventory(_ kind: String) throws -> [ResourceRecord] {
    let native = try cli.resources(kind)
    guard kind == "volume" else { return native }
    let bindings = try BindVolume.inventory()
    let names = Set(native.map(\.id))
    if let conflict = bindings.first(where: { names.contains($0.name) }) {
      throw ComposeError("volume \(conflict.name) exists as both a bind volume and an Apple disk")
    }
    return native + bindings.map(ResourceRecord.init(binding:))
  }

  func ensureResources(for services: [String]) throws {
    try planResources(for: services).createMissing()
  }

  func planResources(
    for services: [String], inventory: [ContainerRecord]? = nil,
    eligible: Set<String> = [], replacing: Set<String> = [], includingUnused: Bool = false
  ) throws -> ProjectResourcePlan {
    var plan = ProjectResourcePlan()
    for kind in ["network", "volume"] {
      let collection = kind + "s"
      let keys =
        includingUnused
        ? Set(project.model[collection].object.keys)
        : project.resourceKeys(collection, for: services)
      if keys.isEmpty { continue }
      let current = try resourceInventory(kind)
      let label = kind == "volume" ? Label.volume : Label.network
      var seen = Set<String>()
      for key in keys.sorted() {
        let entry = project.model[collection][key]
        let name = kind == "network" ? project.networkName(key) : project.volumeName(key)
        let validName =
          kind == "network"
          ? Project.validNetworkName(name) : Project.validVolumeName(name)
        guard validName else {
          throw ComposeError("invalid \(kind) name '\(name)'")
        }
        guard seen.insert(name).inserted else {
          throw ComposeError("duplicate \(kind) name \(name)")
        }
        let existing = current.first { $0.id == name }
        if entry["external"].bool == true {
          guard existing != nil else { throw ComposeError("external \(kind) \(name) not found") }
          continue
        }
        if kind == "network", inventory != nil, ["up", "create"].contains(options.command),
          let prior = renamedNetwork(for: key, in: current)
        {
          plan.renamedNetworks.append((key, prior))
        }
        let binding = kind == "volume" ? try project.bindVolume(key) : nil
        let resource: ProgressResource = kind == "network" ? .network(name) : .volume(name)
        let create: () throws -> Void
        if let binding {
          _ = try binding.mountPath(subpath: "")
          create = {
            try cli.report(.create, resource) {
              if !cli.dryRun { try binding.register() }
            }
          }
        } else {
          let arguments = try resourceArguments(kind: kind, key: key, name: name, entry: entry)
          create = { try cli.run(arguments, .create, resource) }
        }
        guard let record = existing else {
          plan.creates.append(create)
          continue
        }
        guard record.labels[Label.project] == project.name && record.labels[label] == key else {
          throw ComposeError(
            "\(kind) \(name) already exists outside this project. Use external: true to reuse it")
        }
        let sameMount =
          record.binding?.source == binding?.source
          && record.binding?.readOnly == binding?.readOnly
        guard let prior = record.labels[Label.hash], !prior.isEmpty else {
          guard sameMount else { throw ComposeError("cannot verify existing volume \(name)") }
          continue
        }
        if sameMount, try prior == project.resourceHash(kind: kind, entry: entry) { continue }
        if sameMount, prior == digest(try entry.json()) { continue }
        if sameMount && kind == "volume" && record.matchesVolumeSettings(entry) { continue }
        guard let inventory, ["create", "up"].contains(options.command),
          prior.wholeMatch(of: #/[0-9a-f]{64}/#) != nil
        else {
          throw ComposeError(
            "configuration of existing \(kind) \(name) changed. Run up to reconcile it")
        }
        let consumers = Set(inventory.filter { $0.usesResource(kind, named: name) }.map(\.id))
        let held = consumers.subtracting(eligible)
        if !held.isEmpty {
          let message =
            "\(kind) \(name) is still in use by \(held.sorted().joined(separator: ", ")) outside the current selection"
          guard sameMount else { throw ComposeError(message) }
          cli.progressWarning(message, resource: resource, text: message)
          continue
        }
        if kind == "volume" {
          guard try confirmVolumeReplacement(name, entry: entry) else {
            guard sameMount else {
              throw ComposeError("volume \(name) still uses a different mount configuration")
            }
            continue
          }
        } else if !consumers.isSubset(of: replacing) {
          throw ComposeError(
            "network \(name) changed. Apple Container cannot reconnect existing containers. Run up --force-recreate to replace them"
          )
        }
        let subnet = entry["ipam"]["config"].array.first?["subnet"].string ?? ""
        let ipv4Subnet = kind == "network" && !subnet.isEmpty ? try CIDRv4(subnet) : nil
        plan.consumers.formUnion(consumers)
        plan.replacements.append(
          .init(kind: kind, observed: record, ipv4Subnet: ipv4Subnet, create: create))
      }
    }
    return plan
  }

  private func renamedNetwork(for key: String, in networks: [ResourceRecord]) -> ResourceRecord? {
    let name = project.networkName(key)
    let prior = networks.filter {
      $0.id != name && $0.labels[Label.project] == project.name && $0.labels[Label.network] == key
    }
    guard prior.count == 1, let record = prior.first,
      !project.declaredNetworkNames.contains(record.id),
      !record.raw["configuration"]["creationDate"].isNull,
      record.labels[Label.hash]?.wholeMatch(of: #/[0-9a-f]{64}/#) != nil
    else { return nil }
    return record
  }

  func removeRenamedNetworks(_ plan: ProjectResourcePlan) {
    guard !cli.dryRun else { return }
    for (key, observed) in plan.renamedNetworks {
      do {
        let networks = try resourceInventory("network")
        let desired = networks.filter { $0.id == project.networkName(key) }
        guard desired.count == 1, let replacement = desired.first,
          replacement.labels[Label.project] == project.name,
          replacement.labels[Label.network] == key,
          let current = renamedNetwork(for: key, in: networks),
          current.id == observed.id,
          current.raw["configuration"] == observed.raw["configuration"],
          try !cli.inventory().contains(where: { $0.usesResource("network", named: observed.id) })
        else { continue }
        try session.checkForegroundStartup()
        try removeResource(current, kind: "network")
      } catch {
        let warning =
          "could not remove renamed network \(observed.id): \(error.localizedDescription)"
        cli.progressWarning(warning, resource: .network(observed.id), text: warning)
      }
    }
  }

  private func confirmVolumeReplacement(_ name: String, entry: Value) throws -> Bool {
    let flag = entry["x-disposable"]
    if !flag.isNull, flag != true && flag != false {
      cli.progressWarning(
        "volume \(name): x-disposable must be a boolean", resource: .volume(name),
        text: "x-disposable must be a boolean")
    }
    if options.has("yes") { return true }
    if flag == true && !options.has("no-recreate") {
      cli.progressWarning(
        "volume \(name): recreating without confirmation (x-disposable)",
        resource: .volume(name), text: "Recreating disposable volume")
      return true
    }
    guard !cli.dryRun else { return false }
    cli.relinquishProgress()
    let message = "Volume \(name) changed. Recreate it? All data in the volume will be lost. [y/N]"
    cli.progressWarning(message, resource: .volume(name), text: message)
    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    var bytes = [UInt8]()
    while true {
      try session.checkForegroundStartup()
      let ready = poll(&input, 1, 100)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      guard ready > 0 else { return false }
      var byte: UInt8 = 0
      let count = Darwin.read(STDIN_FILENO, &byte, 1)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { return false }
      if count == 0 || byte == 10 { break }
      if bytes.count < 64 {
        bytes.append(byte)
      } else {
        throw ComposeError("volume confirmation is too long")
      }
    }
    try session.checkForegroundStartup()
    let answer = String(decoding: bytes, as: UTF8.self)
    return ["y", "yes"].contains(answer.trimmingCharacters(in: .whitespaces).lowercased())
  }

  func validateNetworkReplacements(_ plan: ProjectResourcePlan) throws {
    let replacements = plan.replacements.filter { $0.kind == "network" }
    guard replacements.contains(where: { $0.ipv4Subnet != nil }) else { return }
    var subnets: [String: CIDRv4] = [:]
    for network in try resourceInventory("network") {
      if let subnet = network.raw["status"]["ipv4Subnet"].string {
        subnets[network.id] = try CIDRv4(subnet)
      }
    }
    for replacement in replacements {
      let name = replacement.observed.id
      subnets.removeValue(forKey: name)
      guard let subnet = replacement.ipv4Subnet else { continue }
      let overlaps = subnets.filter { _, current in
        subnet.contains(current.lower) || current.contains(subnet.lower)
      }
      if let overlap = overlaps.keys.min() {
        throw ComposeError(
          "network \(name): IPv4 subnet \(subnet) overlaps existing network \(overlap)")
      }
      subnets[name] = subnet
    }
  }

  func replaceResources(_ plan: ProjectResourcePlan) throws {
    for change in plan.replacements {
      try session.checkForegroundStartup()
      let record = change.observed
      let kind = change.kind
      let name = record.id
      if !cli.dryRun {
        let remaining = try cli.inventory().filter { $0.usesResource(kind, named: name) }
        guard remaining.isEmpty else {
          throw ComposeError(
            "\(kind) \(name) is still in use by \(remaining.map(\.id).sorted().joined(separator: ", "))"
          )
        }
        let live = try resourceInventory(kind).filter { $0.id == name }
        guard live.count == 1, let current = live.first,
          current.raw["configuration"] == record.raw["configuration"],
          current.binding == record.binding
        else {
          throw ComposeError(
            "\(kind) \(name) changed during reconciliation; retry \(options.command)")
        }
      }
      try session.checkForegroundStartup()
      try removeResource(record, kind: kind)
      try change.create()
    }
  }

  private func removeResource(_ record: ResourceRecord, kind: String) throws {
    if let binding = record.binding {
      try cli.report(.remove, .volume(record.id)) {
        if !cli.dryRun { try binding.unregister() }
      }
    } else {
      try cli.run(
        [kind, "delete", "--", record.id], .remove,
        kind == "network" ? .network(record.id) : .volume(record.id))
    }
  }

  private func resourceArguments(kind: String, key: String, name: String, entry: Value) throws
    -> [String]
  {
    var args = [kind, "create"]
    let labels = try project.resourceLabels(kind: kind, key: key, entry: entry)
    for (key, value) in labels.sorted(by: { $0.key < $1.key }) {
      let label = value.isEmpty ? key : "\(key)=\(value)"
      args += label.hasPrefix("-") ? ["--label=\(label)"] : ["--label", label]
    }
    if kind == "network" {
      args += try networkCreateOptions(entry, name: name)
    } else {
      for (key, item) in entry["driver_opts"].object.sorted(by: { $0.key < $1.key }) {
        guard let value = item.string, !key.isEmpty, !key.hasPrefix("-"), !key.contains("=") else {
          throw ComposeError("invalid driver option for volume \(name)")
        }
        if key == "size" {
          guard validVolumeSize(value, minimum: 1_048_576) else {
            throw ComposeError("invalid volume size for \(name)")
          }
          args += ["-s", value]
        } else {
          if key == "journal" {
            let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard
              value == "none"
                || (["writeback", "ordered", "journal"].contains(String(parts[0]))
                  && (parts.count == 1 || validVolumeSize(String(parts[1]), minimum: 1)))
            else { throw ComposeError("invalid journal option for volume \(name)") }
          }
          args += ["--opt", "\(key)=\(value)"]
        }
      }
    }
    return args + [name]
  }

  private func validVolumeSize(_ value: String, minimum: Double) -> Bool {
    guard let size = try? Measurement<UnitInformationStorage>.parse(parsing: value) else {
      return false
    }
    let bytes = size.converted(to: .bytes).value
    return bytes >= minimum && bytes < Double(UInt64.max)
  }

  private func networkCreateOptions(_ entry: Value, name: String) throws -> [String] {
    let driver = entry["driver"].string ?? "bridge"
    guard ["bridge", "container-network-vmnet"].contains(driver) else {
      throw ComposeError("unsupported network driver \(driver) for \(name)")
    }
    var arguments = entry["internal"].bool == true ? ["--internal"] : []
    if entry["enable_ipv4"].bool == false {
      throw ComposeError("network \(name): Apple container requires IPv4")
    }
    if entry["enable_ipv6"].bool == true {
      throw ComposeError("network \(name): Apple container does not configure guest IPv6 addresses")
    }

    for (key, item) in entry["driver_opts"].object.sorted(by: { $0.key < $1.key }) {
      switch (driver, key) {
      case ("bridge", Project.bridgeMTUOption):
        _ = try Project.bridgeMTU(entry, name: name)
      case ("bridge", BridgeHostBinding.option):
        _ = try BridgeHostBinding(entry, name: name)
      case ("container-network-vmnet", "variant"):
        guard item == "reserved" || item == "allocationOnly", let variant = item.string else {
          throw ComposeError("network \(name): invalid vmnet variant")
        }
        arguments += ["--option", "variant=\(variant)"]
      default:
        throw ComposeError("network \(name): unsupported driver_opts.\(key) for \(driver)")
      }
    }

    let ipam = entry["ipam"]
    if let driver = ipam["driver"].string, !driver.isEmpty, driver != "default" {
      throw ComposeError("unsupported IPAM driver \(driver) for \(name)")
    }
    if !ipam["options"].object.isEmpty {
      throw ComposeError("unsupported IPAM options for \(name)")
    }
    let pools = ipam["config"].array
    guard pools.count <= 1 else {
      throw ComposeError("network \(name): Apple container supports one IPv4 IPAM pool")
    }
    if let pool = pools.first {
      for (field, value) in pool.object.sorted(by: { $0.key < $1.key })
      where !["subnet", "gateway"].contains(field) && !field.hasPrefix("x-")
        && !value.isNull && value != "" && value != .object([:])
      {
        throw ComposeError("network \(name): Apple container does not support IPAM \(field)")
      }
      let subnet = pool["subnet"].string ?? ""
      let gateway = pool["gateway"].string ?? ""
      if !subnet.isEmpty {
        arguments += ["--subnet", try ipv4Subnet(subnet, gateway: gateway, network: name)]
      } else if !gateway.isEmpty {
        throw ComposeError("network \(name): an IPAM gateway requires a subnet")
      }
    }
    return arguments
  }

  private func ipv4Subnet(_ subnet: String, gateway: String, network: String) throws -> String {
    if subnet.contains(":") {
      throw ComposeError(
        "network \(network): Apple container does not configure guest IPv6 addresses")
    }
    let parts = subnet.split(separator: "/", omittingEmptySubsequences: false)
    var address = in_addr()
    guard !subnet.contains("\0"), parts.count == 2, let prefix = Int(parts[1]),
      (1...30).contains(prefix), inet_pton(AF_INET, String(parts[0]), &address) == 1
    else {
      throw ComposeError("network \(network): invalid IPv4 IPAM subnet '\(subnet)'")
    }
    let mask = UInt32.max << (32 - prefix)
    let base = UInt32(bigEndian: address.s_addr)
    guard base & mask == base else {
      throw ComposeError(
        "network \(network): IPAM subnet '\(subnet)' must begin at its network address")
    }
    if !gateway.isEmpty {
      var requested = in_addr()
      let expected = (base + 1).bigEndian
      guard !gateway.contains("\0"), inet_pton(AF_INET, gateway, &requested) == 1,
        requested.s_addr == expected
      else {
        throw ComposeError(
          "network \(network): Apple vmnet requires the first usable IPv4 address as the IPAM gateway"
        )
      }
    }
    return subnet
  }

  func ensureBindDirectories(_ paths: [String], service: String) throws {
    for path in paths {
      if cli.dryRun {
        cli.progressNote("[dry-run] create bind directory \(path)", .create, .service(service))
      } else {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
      }
    }
  }

  func removeResources(selected: Set<String>, removing: [ContainerRecord]) throws {
    let scoped = !options.arguments.isEmpty
    let simulated = cli.dryRun ? Set(removing.map(\.id)) : []
    let remaining = try cli.inventory().filter { !simulated.contains($0.id) }
    let unselected = Set(project.services.keys).union(project.disabledServices.keys)
      .union(project.scheduledJobNames).subtracting(selected)
    let scopedNetworkKeys =
      try scoped && !project.files.isEmpty && !options.has("all-resources")
      ? project.resourceKeys("networks", for: project.order(options.arguments)) : nil
    let scopedVolumeKeys =
      scoped && !project.files.isEmpty && options.has("volumes")
      ? project.resourceKeys("volumes", for: Array(selected))
        .subtracting(project.resourceKeys("volumes", for: Array(unselected))) : nil
    for kind in options.has("volumes") ? ["network", "volume"] : ["network"] {
      let label = kind == "network" ? Label.network : Label.volume
      let collection = kind + "s"
      let entries = project.model[collection].object
      let external = Set(
        entries.values.filter { $0["external"].bool == true }.compactMap { $0["name"].string })
      let scopedKeys = kind == "network" ? scopedNetworkKeys : scopedVolumeKeys
      let current = try resourceInventory(kind)
      for resource in current.sorted(by: { $0.id < $1.id }) {
        guard resource.labels[Label.project] == project.name, let key = resource.labels[label],
          !key.isEmpty, !external.contains(resource.id)
        else { continue }
        if !project.files.isEmpty {
          guard let entry = entries[key], entry["external"].bool != true,
            scopedKeys?.contains(key) != false
          else { continue }
          let desired = kind == "network" ? project.networkName(key) : project.volumeName(key)
          guard desired == resource.id else { continue }
        }
        let owners = remaining.filter { $0.usesResource(kind, named: resource.id) }.map(\.id)
          .sorted()
        if !owners.isEmpty {
          cli.progressWarning(
            "\(kind) \(resource.id) is still in use by \(owners.joined(separator: ", "))",
            resource: kind == "network" ? .network(resource.id) : .volume(resource.id),
            text: "Still in use by \(owners.joined(separator: ", "))")
          continue
        }
        try removeResource(resource, kind: kind)
      }
    }
  }
}

extension ResourceRecord {
  fileprivate func matchesVolumeSettings(_ entry: Value) -> Bool {
    let userLabels = labels.filter { !$0.key.hasPrefix("com.docker.compose.") }
    guard userLabels == entry["labels"].object.compactMapValues(\.string) else { return false }
    if binding != nil { return true }
    return raw["configuration"]["options"].object == entry["driver_opts"].object
  }
}
