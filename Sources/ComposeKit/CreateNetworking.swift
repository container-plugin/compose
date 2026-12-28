import Darwin
import Foundation

extension CreateArguments {
  mutating func addNetworkFlags() throws {
    for field in ["hostname", "domainname"] {
      guard let value = config[field].string, !value.isEmpty else { continue }
      guard usesLinuxRuntime else {
        throw unsupported(field, detail: "requires the Apple Linux runtime")
      }
      guard value.utf8.count <= 64, Self.validDNSName(value) else {
        throw invalid("\(field) must be a valid DNS name of at most 64 bytes")
      }
      needsAPI = true
      add("--\(field)", value)
    }

    let dns = config["dns"].strings
    let dnsOptions = config["dns_opt"].strings
    let dnsSearch = config["dns_search"].strings
    let endpoints = config["networks"].object
    let mac = config["mac_address"].string
    let mode = config["network_mode"].string ?? ""

    if mode == "none" {
      guard modelRelay == nil else { throw invalid("a Mac model relay requires a network") }
      guard endpoints.isEmpty, mac == nil else {
        throw invalid(
          "network_mode: none cannot be combined with network attachments or MAC addresses")
      }
      add("--network", "none")
      if dns.isEmpty && dnsOptions.isEmpty && dnsSearch.isEmpty { argv.append("--no-dns") }
    } else {
      try addNetworkAttachments(mode: mode, endpoints: endpoints, mac: mac)
      if let modelRelay {
        if endpoints.isEmpty && mac == nil { add("--network", "default") }
        add("--network", modelRelay.id)
      }
    }

    for address in dns {
      guard Self.addressFamily(address) != nil else {
        throw invalid("invalid DNS nameserver IP address '\(address)'")
      }
      add("--dns", address)
    }
    for option in dnsOptions {
      guard !option.isEmpty, !option.contains(where: \.isWhitespace) else {
        throw invalid("invalid DNS option '\(option)'")
      }
      add("--dns-option", option)
    }
    var searchDomains = Set<String>()
    for domain in dnsSearch {
      guard domain == "." || Self.validDNSName(domain) else {
        throw invalid("invalid DNS search domain '\(domain)'")
      }
      if searchDomains.insert(domain.lowercased()).inserted { add("--dns-search", domain) }
    }
  }

  private mutating func addNetworkAttachments(mode: String, endpoints: Object, mac: String?) throws
  {
    guard ["", "bridge", "default"].contains(mode) else {
      throw unsupported("network_mode", detail: mode)
    }
    guard mode.isEmpty || endpoints.isEmpty else {
      throw invalid("network_mode and networks cannot both be set")
    }
    resources.attachmentNames.insert(name.lowercased())

    var names = Set<String>()
    let attachments = try NetworkAttachments(config, networks: project.model["networks"])
    for key in attachments.keys {
      let endpoint = endpoints[key] ?? .null
      let field = "networks.\(key)"
      if !usesLinuxRuntime, let request = NetworkAttachments.interfaceRequest(in: endpoint) {
        throw unsupported(field + "." + request.field, detail: "requires the Apple Linux runtime")
      }
      try checkFields(
        endpoint,
        allowing: [
          "aliases", "driver_opts", "gw_priority", "interface_name", "mac_address", "priority",
          "use_service_name_alias",
        ],
        prefix: field + ".")
      if let option = endpoint["driver_opts"].object.keys.sorted().first(where: {
        $0 != NetworkAttachments.interfaceNameOption
      }) {
        throw unsupported(field + ".driver_opts." + option)
      }
      guard project.model["networks"].object[key] != nil else {
        throw invalid("references undefined network '\(key)'")
      }
      let physicalName = project.networkName(key)
      guard Project.validNetworkName(physicalName) else {
        throw invalid("network '\(key)' has invalid Apple network name '\(physicalName)'")
      }
      if physicalName != "default" {
        guard #available(macOS 26, *) else {
          throw unsupported(
            "network '\(physicalName)'", detail: "custom networks require macOS 26 or newer")
        }
      }
      guard names.insert(physicalName).inserted else {
        throw invalid("network '\(physicalName)' is attached more than once")
      }
      let endpointMAC = try endpoint["mac_address"].string.map {
        try networkMAC($0, name: physicalName)
      }
      let serviceMAC = try (key == attachments.macNetwork ? mac : nil).map {
        try networkMAC($0, name: physicalName)
      }
      if let endpointMAC, let serviceMAC, serviceMAC != endpointMAC {
        throw invalid("conflicting service and network MAC addresses for '\(key)'")
      }
      var attachment = [physicalName]
      if let address = endpointMAC ?? serviceMAC { attachment.append("mac=\(address)") }
      let network = project.model["networks"][key]
      if network["driver"].string != "container-network-vmnet",
        let mtu = try Project.bridgeMTU(network, name: physicalName)
      {
        attachment.append("mtu=\(mtu)")
      }
      add("--network", attachment.joined(separator: ","))
    }
    if endpoints.isEmpty, let mac {
      add("--network", "default,mac=\(try networkMAC(mac, name: "default"))")
    }
  }

  private func networkMAC(_ mac: String, name network: String) throws -> String {
    guard
      mac.wholeMatch(
        of: #/(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}|(?:[0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}/#) != nil
    else {
      throw invalid("invalid MAC address '\(mac)' for network '\(network)'")
    }
    return mac.replacingOccurrences(of: "-", with: ":").lowercased()
  }

  private static func validDNSName(_ name: String) -> Bool {
    let canonical = name.hasSuffix(".") ? name.dropLast() : name[...]
    return !canonical.isEmpty && canonical.utf8.count <= 253
      && canonical.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
        $0.wholeMatch(of: #/[a-zA-Z0-9](?:[a-zA-Z0-9_-]{0,61}[a-zA-Z0-9])?/#) != nil
      }
  }

  mutating func addPublishFlags() throws {
    let resolved: [PortBinding]
    if let publications {
      resolved = publications
    } else {
      var plan = PortPlan()
      try plan.add(service: service, name: name, in: engine, oneOff: oneOff, existing: existing)
      resolved = try plan.bindings()[name] ?? []
    }
    resources.ports.formUnion(resolved.map(\.host))
    var ranges: [PublishRange] = []
    for binding in resolved {
      if binding.fixed, let i = ranges.indices.last,
        ranges[i].append(binding.host, target: binding.target)
      {
        continue
      }
      ranges.append(PublishRange(host: binding.host, target: binding.target, fixed: binding.fixed))
    }
    guard ranges.count <= 64 else {
      throw invalid("Apple container supports at most 64 published port specifications")
    }
    for range in ranges { add("--publish", range.argument) }
  }

  static func addressFamily(_ address: String) -> Int32? {
    var v4 = in_addr()
    var v6 = in6_addr()
    if inet_pton(AF_INET, address, &v4) == 1 { return AF_INET }
    if inet_pton(AF_INET6, address, &v6) == 1 { return AF_INET6 }
    return nil
  }
}

private struct PublishRange {
  let host: HostPort
  let target: UInt16
  let fixed: Bool
  private var endHost: UInt16
  private var endTarget: UInt16

  init(host: HostPort, target: UInt16, fixed: Bool) {
    self.host = host
    self.target = target
    self.fixed = fixed
    endHost = host.number
    endTarget = target
  }

  mutating func append(_ next: HostPort, target nextTarget: UInt16) -> Bool {
    guard fixed, host.address == next.address, host.transport == next.transport,
      Int(endHost) + 1 == next.number, Int(endTarget) + 1 == nextTarget
    else { return false }
    endHost = next.number
    endTarget = nextTarget
    return true
  }

  var argument: String {
    let address = host.address.isEmpty ? "" : host.address + ":"
    let source = endHost == host.number ? "\(host.number)" : "\(host.number)-\(endHost)"
    let destination = endTarget == target ? "\(target)" : "\(target)-\(endTarget)"
    return "\(address)\(source):\(destination)/\(host.transport)"
  }
}
