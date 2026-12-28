import Foundation

struct PortBinding {
  let host: HostPort
  let target: UInt16
  let fixed: Bool
}

struct PortPlan {
  private var requests: [PublishRequest] = []
  private let reserved: Set<HostPort>
  private let reclaimable: Set<HostPort>
  private let starting: Bool
  private var running: [String: Set<HostPort>] = [:]

  init(reserved: Set<HostPort> = [], reclaimable: Set<HostPort> = [], starting: Bool = true) {
    self.reserved = reserved
    self.reclaimable = reclaimable
    self.starting = starting
  }

  mutating func retainRunningPorts(of record: ContainerRecord) {
    running[record.id] = Set(LaunchResources(record).ports.map(\.normalized))
  }

  mutating func keep(_ record: ContainerRecord, completes: Bool) {
    let position = requests.count
    for port in record.raw["configuration"]["publishedPorts"].array.flatMap(OperationPort.expand)
    where port.published > 0 {
      requests.append(
        PublishRequest(pinned: port, name: record.id, position: position, completes: completes))
    }
  }

  mutating func add(
    service: String, name: String, in engine: Engine, oneOff: Bool = false,
    existing: ContainerRecord? = nil, completes: Bool = false
  ) throws {
    let config = engine.project.model["services"][service]
    let options = engine.options
    let project = engine.project
    let publish = oneOff ? options.values("publish") : []
    let servicePorts = !oneOff || options.has("service-ports")
    guard !servicePorts || publish.isEmpty else {
      throw ComposeError("service \(service): --service-ports and --publish cannot be combined")
    }
    let ports: [Value]
    if servicePorts {
      ports = config["ports"].array
    } else if publish.isEmpty {
      ports = []
    } else {
      let input: Value = ["ports": .array(publish.map(Value.string))]
      ports = try Normalizer.service(
        input, name: service, directory: project.directory, options: options)["ports"].array
    }
    guard ports.isEmpty || config["network_mode"].string != "none" else {
      throw ComposeError("service \(service): ports cannot be published with network_mode: none")
    }
    let previous = existing?.raw["configuration"]["publishedPorts"].array ?? []
    let position = requests.count
    let defaultAddress =
      try ports.contains(where: { ($0["host_ip"].string ?? "").isEmpty })
      ? project.defaultHostBinding(for: config)?.address ?? "" : ""
    for port in ports {
      let request = try PublishRequest(
        port: port, name: name, service: service, defaultAddress: defaultAddress,
        position: position, completes: completes, previous: previous)
      requests.append(request)
    }
  }

  func bindings(allocating: Bool = true) throws -> [String: [PortBinding]] {
    guard !requests.isEmpty else { return [:] }
    var assignments = requests.map(\.host)
    var owners: [PublishClaim: Set<Int>] = [:]
    var available: [HostPort: Bool] = [:]
    let reserved = Dictionary(grouping: self.reserved, by: \.publishClaim)
    let reclaimable = Dictionary(grouping: self.reclaimable, by: \.publishClaim)
    let order = requests.indices.sorted {
      requests[$0].allocationCount < requests[$1].allocationCount
    }

    func conflicts(
      _ request: PublishRequest, at host: HostPort, with peer: PublishRequest, at peerHost: HostPort
    ) -> Bool {
      if request.name == peer.name { return true }
      if !starting && request.fixed && peer.fixed { return false }
      guard host.conflicts(with: peerHost) else { return false }
      if request.position < peer.position {
        return !request.completes || running[peer.name]?.contains(peerHost.normalized) == true
      }
      return !peer.completes || running[request.name]?.contains(host.normalized) == true
    }

    func conflicts(_ host: HostPort, for index: Int) -> [Int] {
      guard let candidates = owners[host.publishClaim] else { return [] }
      let request = requests[index]
      return candidates.filter { other in
        conflicts(request, at: host, with: requests[other], at: assignments[other])
      }
    }

    func unassign(_ index: Int) {
      owners[assignments[index].publishClaim]?.remove(index)
    }

    func assign(_ host: HostPort, to index: Int) {
      unassign(index)
      assignments[index] = host
      owners[host.publishClaim, default: []].insert(index)
    }

    for index in order where requests[index].fixed {
      let request = requests[index]
      if let other = conflicts(request.host, for: index).min() {
        if request.name == requests[other].name {
          throw ComposeError("overlapping published host port \(request.host.description)")
        }
        throw ComposeError(
          "published host port \(request.host.description) is claimed by both \(requests[other].name) and \(request.name)"
        )
      }
      assign(request.host, to: index)
    }
    func isReserved(_ host: HostPort) -> Bool {
      reserved[host.publishClaim]?.contains(where: host.conflicts) == true
    }
    func canAssign(_ host: HostPort) throws -> Bool {
      if let cached = available[host] { return cached }
      let free =
        try !isReserved(host)
        && (reclaimable[host.publishClaim]?.contains(where: host.conflicts) == true
          || host.probe() != nil)
      available[host] = free
      return free
    }

    func automaticPort(for index: Int) throws -> HostPort? {
      try requests[index].host.automaticPort {
        !isReserved($0) && conflicts($0, for: index).isEmpty
      }
    }

    let allocations = allocating ? order.filter { !requests[$0].fixed } : []
    var assigned = Set<Int>()
    for index in allocations {
      if let host = try requests[index].retained.first(where: {
        try conflicts($0, for: index).isEmpty && canAssign($0)
      }) {
        assign(host, to: index)
        assigned.insert(index)
      }
    }

    func match(_ index: Int, keepingRetained: Bool) throws -> Bool {
      typealias Assignment = (index: Int, host: HostPort)
      var predecessors: [Int: Assignment] = [:]
      var queue = [index]
      var next = 0
      var needsBacktracking = false

      func movable(_ owner: Int) -> Bool {
        !requests[owner].fixed && (!keepingRetained || !assigned.contains(owner))
      }

      func applyAugmentingPath(_ host: HostPort, to index: Int) -> Bool {
        var path: [Assignment] = []
        var claims = Set<PublishClaim>()
        var step: Assignment? = (index, host)
        while let current = step {
          // Different moves could fit against old owners and still conflict with each other.
          guard claims.insert(current.host.publishClaim).inserted else {
            needsBacktracking = true
            return false
          }
          path.append(current)
          step = predecessors[current.index]
        }
        for move in path {
          assign(move.host, to: move.index)
        }
        return true
      }

      while next < queue.count {
        let candidate = queue[next]
        next += 1
        let request = requests[candidate]
        guard let range = request.range else {
          if let host = try automaticPort(for: candidate), applyAugmentingPath(host, to: candidate)
          {
            return true
          }
          continue
        }

        var shared: HostPort?
        for number in range {
          let host = request.host.withNumber(number)
          let occupied = conflicts(host, for: candidate)
          if let owner = occupied.first {
            guard occupied.count == 1 else {
              if occupied.allSatisfy(movable) { needsBacktracking = true }
              continue
            }
            guard predecessors[owner] == nil, movable(owner), try canAssign(host) else { continue }
            predecessors[owner] = (candidate, host)
            queue.append(owner)
          } else if try canAssign(host) {
            if owners[host.publishClaim]?.contains(where: {
              requests[$0].completes != request.completes && host.conflicts(with: assignments[$0])
            }) == true {
              if shared == nil { shared = host }
              continue
            }
            if applyAugmentingPath(host, to: candidate) { return true }
          }
        }
        if let shared, applyAugmentingPath(shared, to: candidate) { return true }
      }

      func canSharePort() -> Bool {
        let first = requests[index]
        guard queue.contains(where: { requests[$0].name != first.name }),
          queue.contains(where: {
            requests[$0].completes || requests[$0].host.address != first.host.address
          })
        else { return false }
        for (offset, candidate) in queue.enumerated() {
          let request = requests[candidate]
          for other in queue[..<offset] {
            let peer = requests[other]
            if let range = request.range, let peerRange = peer.range, !range.overlaps(peerRange) {
              continue
            }
            let peerHost = peer.host.withNumber(request.host.number)
            if !conflicts(request, at: request.host, with: peer, at: peerHost) { return true }
          }
        }
        return false
      }

      guard needsBacktracking || canSharePort() else { return false }

      // A tentative claim can displace several owners. Keep it until each owner has a new port.
      var locked = Set<Int>()
      func reassign(_ pending: [Int]) throws -> Bool {
        guard let candidate = pending.first else { return true }
        let request = requests[candidate]
        func place(_ host: HostPort, displacing occupied: [Int]) throws -> Bool {
          let displaced = occupied.sorted().map { (index: $0, host: assignments[$0]) }
          for owner in displaced { unassign(owner.index) }
          assign(host, to: candidate)
          locked.insert(candidate)
          if try reassign(displaced.map(\.index) + pending.dropFirst()) { return true }
          locked.remove(candidate)
          unassign(candidate)
          for owner in displaced { assign(owner.host, to: owner.index) }
          return false
        }

        guard let range = request.range else {
          guard let host = try automaticPort(for: candidate) else { return false }
          return try place(host, displacing: [])
        }
        for number in range {
          let host = request.host.withNumber(number)
          let occupied = conflicts(host, for: candidate)
          if occupied.allSatisfy({ movable($0) && !locked.contains($0) }),
            try canAssign(host), try place(host, displacing: occupied)
          {
            return true
          }
        }
        return false
      }
      return try reassign([index])
    }

    for index in allocations where !assigned.contains(index) {
      guard
        try match(index, keepingRetained: true)
          || (!assigned.isEmpty && match(index, keepingRetained: false))
      else {
        let request = requests[index]
        throw request.host.unavailable(in: request.range)
      }
    }
    var result: [String: [PortBinding]] = [:]
    for (request, host) in zip(requests, assignments) {
      result[request.name, default: []].append(
        PortBinding(host: host, target: request.target, fixed: request.fixed))
    }
    return result
  }
}

private struct PublishRequest {
  let name: String
  let position: Int
  let completes: Bool
  let host: HostPort
  let target: UInt16
  let last: UInt16
  let retained: [HostPort]

  init(pinned: OperationPort, name: String, position: Int, completes: Bool) {
    self.name = name
    self.position = position
    self.completes = completes
    host = HostPort(address: pinned.host, number: UInt16(pinned.published), transport: pinned.proto)
    target = UInt16(pinned.target)
    last = host.number
    retained = []
  }

  init(
    port: Value, name: String, service: String, defaultAddress: String, position: Int,
    completes: Bool, previous: [Value]
  ) throws {
    func invalid(_ text: String) -> ComposeError { ComposeError("service \(service): \(text)") }
    func unsupported(_ field: String, detail: String) -> ComposeError {
      invalid("Apple container 1.8 does not support \(field) (\(detail))")
    }
    let known: Set<String> = [
      "app_protocol", "host_ip", "mode", "name", "protocol", "published", "target",
    ]
    if let key = port.object.keys.sorted().first(where: {
      !known.contains($0) && !$0.hasPrefix("x-")
    }) {
      throw invalid("unsupported ports.\(key)")
    }
    let transport = port["protocol"].string?.lowercased() ?? "tcp"
    guard ["tcp", "udp"].contains(transport) else {
      throw unsupported("ports.protocol", detail: transport)
    }
    if let mode = port["mode"].string, !["ingress", "host"].contains(mode) {
      throw unsupported("ports.mode", detail: mode)
    }
    guard let target = port["target"].int.flatMap(UInt16.init(exactly:)), target > 0 else {
      throw invalid("invalid target port")
    }
    var address = port["host_ip"].string ?? ""
    if address.hasPrefix("["), address.hasSuffix("]") {
      address = String(address.dropFirst().dropLast())
    }
    guard address.isEmpty || CreateArguments.addressFamily(address) != nil else {
      throw invalid("invalid published port host address '\(address)'")
    }
    guard !address.contains(":") else {
      throw unsupported(
        "ports.host_ip", detail: "Apple does not configure guest IPv6 addresses for forwarding")
    }
    if address.isEmpty { address = defaultAddress }
    let published = port["published"].string ?? "0"
    let raw = published.split(separator: "-", omittingEmptySubsequences: false)
    guard raw.count == 1 || raw.count == 2,
      let lower = raw.first.flatMap({ UInt16($0) }),
      let upper = raw.last.flatMap({ UInt16($0) }), lower <= upper, lower > 0 || upper == 0
    else {
      throw invalid("invalid published port '\(published)'")
    }
    self.name = name
    self.position = position
    self.completes = completes
    self.target = target
    let host = HostPort(address: address, number: lower, transport: transport)
    self.host = host
    self.last = upper
    self.retained = previous.compactMap { port in
      let oldAddress = port["hostAddress"].string ?? ""
      guard port["containerPort"].int == Int(target), port["proto"].string == host.transport,
        oldAddress == host.address || (host.address.isEmpty && oldAddress == "0.0.0.0"),
        let number = port["hostPort"].int.flatMap(UInt16.init(exactly:)), number > 0,
        upper == 0 || (lower...upper).contains(number)
      else { return nil }
      return host.withNumber(number)
    }
  }

  var fixed: Bool { host.number == last && last > 0 }
  var range: ClosedRange<UInt16>? { last == 0 ? nil : host.number...last }
  var allocationCount: Int { range?.count ?? Int.max }
}

private struct PublishClaim: Hashable {
  let number: UInt16
  let transport: String
}

extension HostPort {
  fileprivate var publishClaim: PublishClaim { PublishClaim(number: number, transport: transport) }
}
