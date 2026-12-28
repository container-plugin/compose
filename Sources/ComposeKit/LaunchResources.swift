import Darwin
import Foundation

struct HostPort: Hashable {
  let address: String
  let number: UInt16
  let transport: String

  func conflicts(with other: Self) -> Bool {
    guard transport == other.transport && number == other.number else { return false }
    let wildcards = ["", "0.0.0.0", "::"]
    return address == other.address || wildcards.contains(address)
      || wildcards.contains(other.address)
  }

  var description: String {
    let host = address.contains(":") ? "[\(address)]" : address
    return (host.isEmpty ? "" : host + ":") + "\(number)/\(transport)"
  }

  func withNumber(_ number: UInt16) -> Self {
    Self(address: address, number: number, transport: transport)
  }

  private var localAddress: String { address.isEmpty ? "0.0.0.0" : address }

  var normalized: HostPort {
    HostPort(address: localAddress, number: number, transport: transport)
  }

  func unavailable(in range: ClosedRange<UInt16>?) -> ComposeError {
    ComposeError(
      "no free \(transport) host port on \(localAddress)\(range.map { " in \($0)" } ?? "")")
  }

  func automaticPort(allowing accepts: (Self) -> Bool) throws -> Self? {
    guard let initial = try probe() else { return nil }
    if accepts(initial) { return initial }

    // The kernel cannot see reservations for containers that have not started yet.
    func bound(_ name: String) throws -> Int {
      var value: CInt = 0
      var size = MemoryLayout.size(ofValue: value)
      guard sysctlbyname("net.inet.ip.portrange.\(name)", &value, &size, nil, 0) == 0,
        (1...65535).contains(value)
      else { throw ComposeError("cannot determine the system's automatic port range") }
      return Int(value)
    }
    let first = try bound("first")
    let last = try bound("last")
    let lower = min(first, last)
    let count = abs(last - first) + 1
    for offset in 1...count {
      let number = lower + (max(0, Int(initial.number) - lower) + offset) % count
      let candidate = withNumber(UInt16(number))
      if accepts(candidate), let available = try candidate.probe() { return available }
    }
    return nil
  }

  func probe() throws -> Self? {
    let family = address.contains(":") ? AF_INET6 : AF_INET
    let kind = transport == "tcp" ? SOCK_STREAM : SOCK_DGRAM
    let socket = Darwin.socket(family, kind, 0)
    guard socket != -1 else {
      throw ComposeError(
        "cannot allocate a \(transport) socket: \(String(cString: strerror(errno)))")
    }
    defer { close(socket) }
    if family == AF_INET6 {
      var endpoint = sockaddr_in6()
      endpoint.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      endpoint.sin6_family = sa_family_t(family)
      endpoint.sin6_port = number.bigEndian
      guard inet_pton(family, localAddress, &endpoint.sin6_addr) == 1 else {
        throw ComposeError("invalid host address \(localAddress)")
      }
      guard try Self.bind(socket, endpoint: &endpoint) else { return nil }
      return withNumber(UInt16(bigEndian: endpoint.sin6_port))
    }
    var endpoint = sockaddr_in()
    endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    endpoint.sin_family = sa_family_t(family)
    endpoint.sin_port = number.bigEndian
    guard inet_pton(family, localAddress, &endpoint.sin_addr) == 1 else {
      throw ComposeError("invalid host address \(localAddress)")
    }
    guard try Self.bind(socket, endpoint: &endpoint) else { return nil }
    return withNumber(UInt16(bigEndian: endpoint.sin_port))
  }

  private static func bind<Address>(_ socket: Int32, endpoint: inout Address) throws -> Bool {
    var size = socklen_t(MemoryLayout<Address>.size)
    return try withUnsafeMutablePointer(to: &endpoint) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
        if Darwin.bind(socket, address, size) != 0 {
          if errno == EADDRINUSE { return false }
          throw ComposeError("cannot bind a published port: \(String(cString: strerror(errno)))")
        }
        guard getsockname(socket, address, &size) == 0 else {
          throw ComposeError(
            "cannot determine allocated host port: \(String(cString: strerror(errno)))")
        }
        return true
      }
    }
  }
}

struct LaunchResources {
  enum VolumeAccess { case readOnly, writable }
  var volumes: [String: VolumeAccess] = [:]
  var attachmentNames = Set<String>()
  var ports = Set<HostPort>()

  init() {}

  init(_ record: ContainerRecord) {
    let config = record.raw["configuration"]
    for mount in config["mounts"].array {
      if let name = mount["type"]["volume"]["name"].string {
        let readOnly = mount["options"].strings.contains("ro")
        if volumes[name] != .writable { volumes[name] = readOnly ? .readOnly : .writable }
      }
    }
    for network in config["networks"].array {
      let options = network["options"]
      for name in options["aliases"].strings + options["hostname"].strings {
        attachmentNames.insert((name.hasSuffix(".") ? String(name.dropLast()) : name).lowercased())
      }
    }
    for binding in config["publishedPorts"].array {
      guard let port = binding["hostPort"].int, (1...65535).contains(port) else { continue }
      let count = binding["count"].int ?? 1
      guard (1...(65536 - port)).contains(count) else { continue }
      for offset in 0..<count {
        ports.insert(
          HostPort(
            address: binding["hostAddress"].string ?? "", number: UInt16(port + offset),
            transport: binding["proto"].string ?? "tcp"))
      }
    }
  }

  var stopped: Self {
    var claims = Self()
    claims.attachmentNames = attachmentNames
    return claims
  }
}

struct LaunchReservations {
  private var owners: [String: LaunchResources] = [:]

  init(_ inventory: [ContainerRecord], removing: [ContainerRecord] = []) {
    let removed = Set(removing.map(\.id))
    for item in inventory where !removed.contains(item.id) {
      let claims = LaunchResources(item)
      owners[item.id] = item.running ? claims : claims.stopped
    }
  }

  var ports: Set<HostPort> { Set(owners.values.flatMap(\.ports)) }

  mutating func releasePorts(for ids: Set<String>) -> Set<HostPort> {
    var released = Set<HostPort>()
    for id in ids {
      guard let ports = owners[id]?.ports, !ports.isEmpty else { continue }
      released.formUnion(ports)
      owners[id]?.ports.removeAll()
    }
    return released
  }

  mutating func reserveCreated(_ resources: LaunchResources, for id: String) throws {
    try reserve(resources.stopped, for: id, completesBeforeNext: false)
    owners[id]?.ports = resources.ports
  }

  mutating func reserve(_ resources: LaunchResources, for id: String, completesBeforeNext: Bool)
    throws
  {
    owners[id] = nil
    for owner in owners.keys.sorted() {
      guard let current = owners[owner] else { continue }
      for name in resources.volumes.keys.sorted() {
        if let access = current.volumes[name],
          access == .writable || resources.volumes[name] == .writable
        {
          throw ComposeError(
            "volume \(name) cannot be attached to \(owner) and \(id) at the same time with write access. Mount it read-only in both services or share a bind mount"
          )
        }
      }
      if let alias = resources.attachmentNames.intersection(current.attachmentNames).sorted().first
      {
        throw ComposeError(
          "network alias \(alias) is claimed by both \(owner) and \(id). Apple container requires unique aliases"
        )
      }
      for port in resources.ports where current.ports.contains(where: port.conflicts) {
        throw ComposeError(
          "published host port \(port.description) is claimed by both \(owner) and \(id)")
      }
    }
    owners[id] = completesBeforeNext ? resources.stopped : resources
  }
}

struct LaunchEnvironment {
  let position: Int
  let configured: [String: String?]
  let overrides: [String: String]
  let defaultHostname: String?

  func flags(
    for provider: ProviderEnvironment, proxyDefaults: [String: String]
  ) -> (flags: [String], hasRemovals: Bool, proxies: [String: String]) {
    var values = configured
    for (name, value) in provider.values { values[name] = value }
    for (name, value) in overrides { values[name] = value }
    var proxies = proxyDefaults.filter { !values.keys.contains($0.key) }
    var result: [String] = []
    var hasRemovals = false
    if let defaultHostname, !values.keys.contains("HOSTNAME") {
      values["HOSTNAME"] = defaultHostname
      result += ["--label", "\(Label.generatedHostname)=true"]
    }
    if let fingerprint = provider.fingerprint {
      result += ["--label", "\(ProviderEnvironment.label)=\(fingerprint)"]
    }
    for (name, value) in values.sorted(by: { $0.key < $1.key }) {
      guard let value else {
        hasRemovals = true
        result.append("--unset-env=\(name)")
        continue
      }
      if DockerBuildProxy.variableNames.contains(name) {
        proxies[name] = value
      } else {
        let assignment = "\(name)=\(value)"
        result += name.hasPrefix("-") ? ["--env=\(assignment)"] : ["--env", assignment]
      }
    }
    return (result, hasRemovals, proxies)
  }
}

struct LaunchCommand {
  var arguments: [String]
  let proxies: [String: String]

  func prepare() throws -> PreparedLaunch {
    try PreparedLaunch(arguments: arguments, proxies: proxies)
  }
}

struct PreparedLaunch {
  let arguments: [String]
  private let file: URL?

  static func needsNativeEncoding(_ proxies: [String: String]) -> Bool {
    proxies.values.contains { $0.rangeOfCharacter(from: .newlines) != nil }
  }

  init(arguments: [String], proxies: [String: String]) throws {
    guard !proxies.isEmpty else {
      self.arguments = arguments
      file = nil
      return
    }
    guard !proxies.values.contains(where: { $0.utf8.contains(0) }) else {
      throw ComposeError("proxy environment values cannot contain a NUL character")
    }
    let flag: String
    let data: Data
    // Apple's env-file parser splits values at every Unicode newline.
    if Self.needsNativeEncoding(proxies) {
      flag = "--proxy-environment-file"
      data = try JSONEncoder().encode(proxies)
    } else {
      flag = "--env-file"
      let entries = proxies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }
      data = Data(entries.joined().utf8)
    }
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("compose-proxy-\(UUID().uuidString)")
    try RuntimeFile(location: url, contents: data, mode: 0o600).install()
    file = url
    var result = arguments
    result.insert(contentsOf: [flag, url.path], at: 1)
    self.arguments = result
  }

  func close() {
    if let file { _ = unlink(file.path) }
  }
}

struct ContainerLaunch {
  var baseArguments: [String]
  let needsAPI: Bool
  let environment: LaunchEnvironment
  let oneOff: Bool

  var arguments: [String] { command(with: ProviderEnvironment(), proxyDefaults: [:]).arguments }

  func command(
    using cli: AppleCLI, with provider: ProviderEnvironment = ProviderEnvironment()
  ) -> LaunchCommand {
    command(with: provider, proxyDefaults: cli.dryRun ? [:] : DockerBuildProxy.launchEnvironment())
  }

  private func command(
    with provider: ProviderEnvironment, proxyDefaults: [String: String]
  ) -> LaunchCommand {
    var result = baseArguments
    let resolved = environment.flags(for: provider, proxyDefaults: proxyDefaults)
    if needsAPI || resolved.hasRemovals || PreparedLaunch.needsNativeEncoding(resolved.proxies) {
      let action: NativeCommand = result[0] == "run" ? .run : .create
      result[0] = action.rawValue
    }
    result.insert(contentsOf: resolved.flags, at: environment.position)
    return LaunchCommand(arguments: result, proxies: resolved.proxies)
  }

  let resources: LaunchResources
  let files: [RuntimeFile]
  let volumeInitialization: VolumeInitialization?
  let imageMounts: [ImageMount]
  let hosts: ServiceHosts?
  let modelRelay: ModelRelay?
  let inheritedEntrypoint: InheritedEntrypoint?
  let volumeInheritanceHash: String?
  let volumeExports: [InheritedVolume]
  let newAnonymousVolumes: [AnonymousVolume]
  let bindDirectories: [String]
  let bindFileMirrors: [BindFileMirror]
  let replacedAnonymousVolumes: Set<String>
  let fileSnapshotChanged: Bool

  func imageMountFingerprint(_ mountedImages: [ImageTarget: String]) -> String? {
    let fingerprints = imageMounts.compactMap { $0.fingerprint(mountedImages) }
    guard !fingerprints.isEmpty, fingerprints.count == imageMounts.count else { return nil }
    return digest(fingerprints.joined(separator: "/"))
  }
}
