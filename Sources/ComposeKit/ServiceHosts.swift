import Darwin
import Foundation
import Synchronization
import notify

struct ServiceHosts {
  static func guestHostname(for id: String) -> String {
    String(id.prefix { $0 != "." })
  }

  private let settings: Value
  private let service: String

  var networks: Object { settings["networks"].object }
  var mounted: Bool { settings["mounted"].bool != false }
  var gatewayNetwork: String? { settings["gateway_network"].string }
  var extraHosts: [String] { settings["extra_hosts"].strings }
  var links: [String] { settings["links"].strings }
  var externalLinks: [String] { settings["external_links"].strings }

  init(
    project: Project, service: String, config: Value, useAliases: Bool, mounted: Bool,
    modelRelay: ModelRelay?
  ) throws {
    let keys = try NetworkAttachments(config, networks: project.model["networks"]).keys
    var endpoints: Object = [:]
    for key in keys {
      let endpoint = config["networks"][key]
      let aliases = useAliases ? endpoint["aliases"].strings : []
      let network = project.networkName(key)
      let useService = useAliases && endpoint["use_service_name_alias"].bool != false
      if let invalid = (aliases + (useService ? [Self.serviceAlias(service)] : [])).first(where: {
        !Self.validHost($0)
      }) {
        throw ComposeError(
          "service \(service): invalid Compose alias '\(invalid)' for '\(network)'")
      }
      endpoints[network] = [
        "aliases": .array(aliases.map(Value.string)),
        "use_service_name_alias": .bool(useService),
        "external": .bool(project.model["networks"][key]["external"].bool == true),
      ]
    }
    let extras = config["extra_hosts"].strings
    let links = config["links"].strings
    let externalLinks = config["external_links"].strings
    let hasNetwork = config["network_mode"].string != "none"
    if !externalLinks.isEmpty && !hasNetwork {
      throw ComposeError("service \(service): external_links requires a network attachment")
    }
    if endpoints.isEmpty && hasNetwork {
      endpoints["default"] = ["use_service_name_alias": false]
    }
    if let modelRelay {
      guard endpoints[modelRelay.id] == nil,
        !extras.contains(where: { $0.lowercased().hasPrefix(ModelRelay.hostname + "=") })
      else { throw ComposeError("service \(service): conflicting model relay network or host") }
      endpoints[modelRelay.id] = [
        "use_service_name_alias": false, "model_owner": .string(modelRelay.owner),
      ]
    }
    var data: Value = [
      "networks": .object(endpoints), "extra_hosts": .array(extras.map(Value.string)),
      "links": .array(links.map(Value.string)),
      "external_links": .array(externalLinks.map(Value.string)), "mounted": .bool(mounted),
      "hash": .string(try project.serviceHash(service)),
    ]
    for field in ["hostname", "domainname"] {
      if let value = config[field].string, !value.isEmpty { data[field] = .string(value) }
    }
    for mapping in extras {
      let parts = mapping.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2, Self.validHost(String(parts[0])),
        parts[1] == "host-gateway" || Self.validAddress(String(parts[1]))
      else {
        throw ComposeError(
          "service \(service): invalid extra_hosts entry. Use HOST=IP or HOST=host-gateway")
      }
      if parts[1] == "host-gateway" {
        guard hasNetwork else {
          throw ComposeError("service \(service): host-gateway requires a network attachment")
        }
        data["gateway_network"] = .string(keys.first.map(project.networkName) ?? "default")
      }
    }
    for link in links {
      let parts = Self.linkParts(link, serviceTarget: true)
      guard Self.validHost(Self.serviceAlias(parts.target)), Self.validHost(parts.alias) else {
        throw ComposeError("service \(service): invalid link '\(link)'. Use SERVICE[:ALIAS]")
      }
    }
    for link in externalLinks {
      let parts = Self.linkParts(link, serviceTarget: false)
      guard Self.validHost(parts.target), Self.validHost(parts.alias) else {
        throw ComposeError(
          "service \(service): invalid external_links entry '\(link)'. Use CONTAINER[:ALIAS]")
      }
    }
    settings = data
    self.service = service
  }

  init?(_ record: ContainerRecord) {
    guard let project = record.project, let hash = record.configHash, let service = record.service,
      let data = try? RuntimeFileSnapshot.readPrivate(
        Self.location(project: project, id: record.id)),
      let decoded = try? JSONDecoder().decode(Value.self, from: data),
      decoded["hash"].string == hash
    else { return nil }
    settings = decoded
    self.service = service
  }

  fileprivate static func verifiedPublisher(_ record: ContainerRecord) -> Self? {
    guard let name = record.project, record.isWorkload(in: name),
      let identity = record.startIdentity,
      ObservedStart.read(record, projectName: name)?.instance == identity
        || Project.ownsAttachedRun(record)
    else { return nil }
    return Self(record)
  }

  private static func location(project: String, id: String) -> URL {
    Project.runtimeFiles(project: project, id: id).appendingPathComponent("hosts.json")
  }

  func file(project: String, id: String) throws -> RuntimeFile {
    try RuntimeFile(
      location: Self.location(project: project, id: id),
      contents: JSONEncoder().encode(settings), mode: 0o600)
  }

  private static func linkParts(_ link: String, serviceTarget: Bool) -> (
    target: String, alias: String
  ) {
    let parts = link.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let target = parts.first.map(String.init) ?? ""
    let defaultAlias = serviceTarget ? serviceAlias(target) : target
    return (target, parts.count > 1 ? String(parts[1]) : defaultAlias)
  }

  private static func serviceAlias(_ service: String) -> String {
    guard !validHost(service),
      service.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_][A-Za-z0-9_-]*)*/#) != nil
    else { return service }
    return GeneratedName.shorten(service, separator: "-", identity: service)
  }

  private static func validHost(_ name: String) -> Bool {
    !name.isEmpty && name.utf8.count <= 253
      && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
        $0.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_-]{0,62}/#) != nil
      }
  }

  private static func aliases(for service: String, endpoint: Value?) -> [String] {
    guard let endpoint else { return [] }
    let local = endpoint["use_service_name_alias"].bool != false ? [serviceAlias(service)] : []
    return local + endpoint["aliases"].strings
  }

  fileprivate static func validAddress(_ text: String) -> Bool {
    var ipv4 = in_addr()
    var ipv6 = in6_addr()
    return !text.contains("\0")
      && (inet_pton(AF_INET, text, &ipv4) == 1 || inet_pton(AF_INET6, text, &ipv6) == 1)
  }

  fileprivate func entries(
    id: String, project: String, inventory: [HostPeer], gateway: String?
  ) -> String {
    var entries = ["127.0.0.1 localhost", "::1 localhost ip6-localhost ip6-loopback"]
    var overrides: Set<String> = ["localhost", "ip6-localhost", "ip6-loopback"]
    if networks.values.contains(where: { !$0["model_owner"].isNull }) {
      overrides.insert(ModelRelay.hostname)
    }
    for mapping in extraHosts {
      let parts = mapping.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2, Self.validHost(String(parts[0])) else { continue }
      let address = parts[1] == "host-gateway" ? gateway : String(parts[1])
      guard let address, Self.validAddress(address) else { continue }
      entries.append("\(address) \(parts[0])")
      overrides.insert(parts[0].lowercased())
    }
    let linked = Dictionary(
      grouping: links.map { Self.linkParts($0, serviceTarget: true) }, by: { $0.target })
    let external = Dictionary(
      grouping: externalLinks.map { Self.linkParts($0, serviceTarget: false) }, by: { $0.target })
    let hostname = settings["hostname"].string ?? Self.guestHostname(for: id)
    let qualified = settings["domainname"].string.map { "\(hostname).\($0)" } ?? hostname
    let namesForSelf = [qualified, Self.guestHostname(for: hostname)]
    var ownAddress = false
    var seen: [String: Set<String>] = [:]
    for peer in inventory {
      let explicit = external[peer.id, default: []].map { $0.alias }
      for network in peer.networks {
        guard let key = network["network"].string, let local = networks[key],
          let address = network["ipv4Address"].string?.split(separator: "/").first.map(String.init),
          Self.validAddress(address)
        else { continue }
        if let owner = local["model_owner"].string {
          if peer.id == key, peer.record.labels[Label.modelOwner] == owner {
            entries.append("\(address) \(ModelRelay.hostname)")
          }
          continue
        }
        let endpoint = peer.hosts?.networks[key]
        let sameProject = peer.project == project
        let shared =
          endpoint != nil
          && (local["external"].bool == true || endpoint?["external"].bool == true)
        var aliases = explicit
        if let service = peer.service, sameProject || shared {
          aliases += [peer.id] + Self.aliases(for: service, endpoint: endpoint)
          if sameProject && !peer.oneOff {
            aliases += linked[service, default: []].map { $0.alias }
          }
        }
        if peer.id == id {
          ownAddress = true
          if settings["hostname"].isNull && settings["domainname"].isNull {
            aliases.append(hostname)
          } else {
            aliases = namesForSelf + aliases
          }
        }
        let names = aliases.filter {
          Self.validHost($0) && !overrides.contains($0.lowercased())
            && seen[address, default: []].insert($0.lowercased()).inserted
        }
        if !names.isEmpty { entries.append("\(address) " + names.joined(separator: " ")) }
      }
    }
    if !ownAddress {
      let names =
        (settings["hostname"].isNull && settings["domainname"].isNull
          ? [id, hostname] : namesForSelf + [id])
        + networks.keys.sorted().flatMap { key in
          Self.aliases(for: service, endpoint: networks[key])
        }
      let local = names.filter {
        Self.validHost($0) && !overrides.contains($0.lowercased())
          && seen["127.0.1.1", default: []].insert($0.lowercased()).inserted
      }
      if !local.isEmpty { entries.append("127.0.1.1 " + local.joined(separator: " ")) }
    }
    return entries.joined(separator: "\n") + "\n"
  }
}

private struct HostPeer {
  let record: ContainerRecord
  let hosts: ServiceHosts?
  var id: String { record.id }
  var project: String? { record.project }
  var service: String? { record.service }
  var oneOff: Bool { record.oneOff }
  var networks: [Value] { record.raw["status"]["networks"].array }

  init(_ record: ContainerRecord, hosts: ServiceHosts?) {
    self.record = record
    self.hosts = hosts
  }

  func gateway(for network: String) -> String? {
    networks.first { $0["network"].string == network }?["ipv4Gateway"].string
  }
}

extension Project {
  fileprivate var hostsDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/Application Support/container-compose/hosts", isDirectory: true
      )
      .appendingPathComponent(digest(name), isDirectory: true)
  }

  func hostFile(_ id: String) -> URL {
    hostsDirectory.appendingPathComponent(digest(id))
  }

  func notifyHostChanges(for record: ContainerRecord) {
    guard record.project == name else { return }
    notifyHostChanges(on: record.hostChangeNetworks)
  }

  func notifyHostChanges(on networks: Set<String>) {
    for network in networks where Project.validNetworkName(network) {
      _ = notify_post(HostsObservation.notification(for: network))
    }
  }

  fileprivate func ownedHosts(_ record: ContainerRecord) -> ServiceHosts? {
    guard record.isWorkload(in: name), let settings = ServiceHosts(record), settings.mounted
    else { return nil }
    let file = hostFile(record.id)
    let home = FileManager.default.homeDirectoryForCurrentUser
    let stablePath = home.resolvingSymlinksInPath().path + file.path.dropFirst(home.path.count)
    guard
      record.raw["configuration"]["mounts"].array.contains(where: { mount in
        guard mount["destination"] == "/etc/hosts", !mount["type"]["virtiofs"].isNull,
          mount["options"].strings.contains("ro"), let source = mount["source"].string
        else { return false }
        return source == file.path || source == stablePath
      })
    else { return nil }
    return settings
  }
}

extension Engine {
  func prepareHosts(_ id: String, settings: ServiceHosts) throws {
    guard !cli.dryRun, settings.mounted else { return }
    let inventory = try hostPeers(alsoFor: Set(settings.networks.keys))
    let gateway = try settings.gatewayNetwork.map(hostGateway)
    try writeHosts(id, settings: settings, inventory: inventory, gateway: gateway, create: true)
  }

  func prepareExistingHosts(_ record: ContainerRecord) throws {
    try modelRelay(for: record)?.ensureRunning(in: self)
    guard !cli.dryRun, let settings = ServiceHosts(record), settings.mounted else { return }
    let inventory = try hostPeers(alsoFor: Set(settings.networks.keys))
    let gateway = try settings.gatewayNetwork.map(hostGateway)
    try writeHosts(
      record.id, settings: settings, inventory: inventory, gateway: gateway, create: false)
  }

  private func hostPeers(
    alsoFor preparing: Set<String> = [], inventory: [ContainerRecord]? = nil,
    observing: Bool = false
  ) throws -> [HostPeer] {
    let running = try (inventory ?? cli.inventory()).filter(\.running)
    let localNetworks =
      observing
      ? preparing
      : preparing.union(
        running.filter { $0.project == project.name }.flatMap(\.hostNetworks))
    return running.filter {
      !localNetworks.isDisjoint(with: $0.hostNetworks) || (!observing && $0.project == project.name)
    }
    .sorted {
      ($0.project ?? "", $0.service ?? "", $0.index, $0.id)
        < ($1.project ?? "", $1.service ?? "", $1.index, $1.id)
    }
    .map { record in
      let settings =
        record.project != project.name
        ? ServiceHosts.verifiedPublisher(record) : ServiceHosts(record)
      return HostPeer(record, hosts: settings)
    }
  }

  private func hostGateway(_ network: String) throws -> String {
    try hostGateway(network, records: cli.resources("network"))
  }

  private func hostGateway(
    _ network: String, check: () throws -> Void, timeout: Double? = nil
  ) throws -> String {
    guard
      case .array(let entries) = try cli.supervisionJSON(
        ["network", "list", "--format", "json"], timeout: timeout, check: check)
    else { throw ComposeError("expected a JSON array from container network list") }
    return try hostGateway(network, records: entries.map(ResourceRecord.init))
  }

  private func hostGateway(_ network: String, records: [ResourceRecord]) throws -> String {
    guard
      let gateway = records.first(where: { $0.id == network })?
        .raw["status"]["ipv4Gateway"].string, ServiceHosts.validAddress(gateway)
    else { throw ComposeError("cannot determine host-gateway on network \(network)") }
    return gateway
  }

  private func writeHosts(
    _ id: String, settings: ServiceHosts, inventory: [HostPeer], gateway: String?, create: Bool,
    background: Bool = false
  ) throws {
    let file = project.hostFile(id)
    if create {
      try FileManager.default.createDirectory(
        at: project.hostsDirectory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    let fd =
      create
      ? open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o644)
      : RuntimeFileSnapshot.openPrivate(file, mode: O_RDWR)
    if fd < 0 && !create && errno == ENOENT { return }
    guard fd >= 0 else {
      throw ComposeError(
        "cannot prepare host entries for \(id): \(String(cString: strerror(errno)))")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1
    else { throw ComposeError("invalid managed host entries for \(id)") }
    if flock(fd, background ? LOCK_EX | LOCK_NB : LOCK_EX) != 0 {
      if background && errno == EWOULDBLOCK { throw Session.LockBusy() }
      throw ComposeError("cannot lock host entries for \(id)")
    }
    // Virtiofs can retain the mounted inode and its old size across a guest restart.
    var data = Data(
      settings.entries(id: id, project: project.name, inventory: inventory, gateway: gateway).utf8)
    let previous = try handle.readToEnd() ?? Data()
    let page = Int(getpagesize())
    let capacity = max(previous.count, (data.count + page - 1) / page * page)
    if data.count < capacity {
      data.append(Data(repeating: 32, count: capacity - data.count - 1))
      data.append(10)
    }
    if previous == data { return }
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: data)
    try handle.truncate(atOffset: UInt64(data.count))
  }

  func refreshHosts(
    inventory snapshot: [ContainerRecord]? = nil, check: () throws -> Void = {}
  ) throws {
    guard !cli.dryRun, FileManager.default.fileExists(atPath: project.hostsDirectory.path) else {
      return
    }
    try withHostsLock {
      let inventory = try hostPeers(inventory: snapshot)
      for peer in inventory where peer.project == project.name {
        guard let settings = peer.hosts, settings.mounted else { continue }
        let gateway = try settings.gatewayNetwork.map { name in
          if let gateway = peer.gateway(for: name) { return gateway }
          return try snapshot == nil ? hostGateway(name) : hostGateway(name, check: check)
        }
        try writeHosts(
          peer.id, settings: settings, inventory: inventory, gateway: gateway, create: false)
      }
    }
  }

  func refreshHosts(afterChangeTo id: String) {
    do { try refreshHosts() } catch { warn("could not refresh host entries for \(id): \(error)") }
  }

  func observeHosts(
    for instance: ContainerRecord, while active: @escaping @Sendable () -> Bool
  ) -> HostsObservation? {
    guard !cli.dryRun, instance.running, let identity = instance.startIdentity,
      let settings = project.ownedHosts(instance)
    else { return nil }
    let networks = instance.hostNetworks.intersection(settings.networks.keys)
      .filter { Project.validNetworkName($0) }
    guard !networks.isEmpty else { return nil }
    return HostsObservation(networks: networks) {
      func check() throws {
        guard active() else { throw CancellationError() }
      }
      do {
        try check()
        return try withHostsLock(background: true) {
          guard let snapshot = try? cli.supervisionInventory(timeout: 2, check: check) else {
            try check()
            return false
          }
          guard let current = snapshot.first(where: { $0.id == instance.id }) else { return false }
          guard current.running, current.isSameContainer(as: instance),
            current.startIdentity == identity,
            let settings = project.ownedHosts(current)
          else { return true }
          let peers = try hostPeers(
            alsoFor: current.hostNetworks.intersection(settings.networks.keys),
            inventory: snapshot, observing: true)
          var gateway: String?
          if let name = settings.gatewayNetwork {
            gateway =
              peers.first(where: { $0.id == current.id })?.gateway(for: name)
              ?? (try? hostGateway(name, check: check, timeout: 2))
            if gateway == nil {
              try check()
              return false
            }
          }
          try check()
          try writeHosts(
            current.id, settings: settings, inventory: peers, gateway: gateway, create: false,
            background: true)
          return true
        }
      } catch is Session.LockBusy {
        return false
      } catch {
        return true
      }
    }
  }

  private func withHostsLock<T>(background: Bool = false, _ action: () throws -> T) throws -> T {
    let directory = project.hostsDirectory.deletingLastPathComponent()
    let file = directory.appendingPathComponent(digest(project.name) + ".lock")
    let fd =
      background
      ? RuntimeFileSnapshot.openPrivate(file, mode: O_RDWR)
      : open(file.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_CREAT, 0o600)
    if fd < 0 && background && errno == ENOENT { throw Session.LockBusy() }
    guard fd >= 0 else { throw ComposeError("cannot open hosts lock for \(project.name)") }
    defer { close(fd) }
    if flock(fd, background ? LOCK_EX | LOCK_NB : LOCK_EX) != 0 {
      if background && errno == EWOULDBLOCK { throw Session.LockBusy() }
      throw ComposeError("cannot lock host entries for \(project.name)")
    }
    return try action()
  }

  func discardHosts(_ id: String) {
    guard !cli.dryRun else { return }
    try? FileManager.default.removeItem(at: project.hostFile(id))
    _ = rmdir(project.hostsDirectory.path)
  }
}

extension ContainerRecord {
  fileprivate var hostNetworks: Set<String> {
    Set(raw["status"]["networks"].array.compactMap { $0["network"].string })
  }

  var hostChangeNetworks: Set<String> {
    hostNetworks.union(raw["configuration"]["networks"].array.compactMap { $0["network"].string })
  }
}

final class HostsObservation: Sendable {
  private let queue = DispatchQueue(label: "compose.hosts.observe")
  private let pending = Mutex(false)
  private let active = Mutex(true)
  private let tokens = Mutex<[Int32]>([])
  private let refresh: @Sendable () -> Bool

  fileprivate static func notification(for network: String) -> String {
    let key = digest(Project.runtimeDirectory.path + "/" + network)
    return "user.uid.\(geteuid()).org.container-compose.hosts.\(key)"
  }

  fileprivate init(networks: Set<String>, refresh: @escaping @Sendable () -> Bool) {
    self.refresh = refresh
    for network in networks {
      var token: Int32 = 0
      if notify_register_dispatch(
        Self.notification(for: network), &token, queue,
        { [weak self] _ in
          self?.schedule()
        }) == NOTIFY_STATUS_OK
      {
        tokens.withLock { $0.append(token) }
      }
    }
    // Take a fresh snapshot after subscribing, including changes before the first subscription.
    schedule()
  }

  func cancel() {
    active.withLock { $0 = false }
    tokens.withLock { entries in
      for token in entries { _ = notify_cancel(token) }
      entries.removeAll()
    }
  }

  private func schedule(after delay: Int = 100, retryDelay: Int = 500) {
    guard active.withLock({ $0 }),
      pending.withLock({ pending in
        if pending { return false }
        pending = true
        return true
      })
    else { return }
    queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
      guard let self else { return }
      pending.withLock { $0 = false }
      if active.withLock({ $0 }), !refresh() {
        schedule(after: retryDelay, retryDelay: min(retryDelay * 2, 30_000))
      }
    }
  }

  deinit { cancel() }
}
