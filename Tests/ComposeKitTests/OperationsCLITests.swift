import ContainerResource
import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct OperationsCLITests {
  @available(macOS 26, *)
  @Test func validatesNetworkOptionsBeforeCreatingResources() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    let base = """
      services:
        app:
          image: alpine:3.23
          networks: [lan]
      networks:
        lan:
      """
    let options = ["-p", "net-options", "-f", path.path, "--dry-run", "create"]
    let supported = """
          enable_ipv6: false
          ipam:
            config:
              - subnet: 10.223.118.0/24
                gateway: 10.223.118.1
      """
    try Data((base + "\n" + supported).utf8).write(to: path)
    let created = try fixture.invoke(options)
    try #require(created.status == 0, Comment(rawValue: created.error))
    #expect(created.error.contains("[dry-run] container network create net-options_lan"))

    for (configuration, diagnostic) in [
      (
        supported.replacingOccurrences(of: "118.1", with: "118.254"),
        "requires the first usable IPv4 address"
      ),
      ("    enable_ipv6: true", "does not configure guest IPv6 addresses"),
      ("    ipam: {config: [{subnet: 'fd23:ee81:54ae::/64'}]}", "guest IPv6 addresses"),
      (
        "    ipam: {config: [{subnet: 10.223.118.0/24, ip_range: 10.223.118.16/28}]}",
        "IPAM ip_range"
      ),
      (
        "    driver_opts: {com.docker.network.bridge.enable_icc: 'false'}",
        "unsupported driver_opts."
      ),
      ("    driver_opts: {com.docker.network.driver.mtu: '9000'}", "must be between 1280 and 1500"),
      (
        "    driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.999'}",
        "must be an IPv4 address"
      ),
      (
        "    driver_opts: {com.docker.network.bridge.host_binding_ipv4: '::1'}",
        "must be an IPv4 address"
      ),
    ] {
      try Data((base + "\n" + configuration).utf8).write(to: path)
      let rejected = try fixture.invoke(options)
      #expect(rejected.status != 0)
      #expect(rejected.error.contains(diagnostic), Comment(rawValue: rejected.error))
      #expect(!rejected.error.contains("[dry-run] container network create"))
    }
  }

  @available(macOS 26, *)
  @Test func rejectsLayeredIPAMThatExceedsAppleNetworkCapacity() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let base = fixture.directory.appendingPathComponent("base.yaml")
    let overlay = fixture.directory.appendingPathComponent("overlay.yaml")
    try """
    services: {app: {image: alpine:3, networks: [lan]}}
    networks:
      lan:
        ipam:
          config:
            - {subnet: 10.223.118.0/24, gateway: 10.223.118.1}
            - {subnet: 'fd23:ee81:54ae::/64'}
    """.write(to: base, atomically: true, encoding: .utf8)
    let update = "networks: {lan: {ipam: {config: "
    let pool = "[{subnet: 10.223.118.0/24}]"
    let arguments = [
      "-p", "net-options", "-f", base.path, "-f", overlay.path, "--dry-run", "create",
    ]

    try (update + pool + "}}}").write(to: overlay, atomically: true, encoding: .utf8)
    let rejected = try fixture.invoke(arguments)
    #expect(rejected.status != 0)
    #expect(rejected.error.contains("Apple container supports one IPv4 IPAM pool"))
    #expect(!rejected.error.contains("[dry-run] container network create"))

    try (update + "!override " + pool + "}}}").write(to: overlay, atomically: true, encoding: .utf8)
    let created = try fixture.invoke(arguments)
    try #require(created.status == 0, Comment(rawValue: created.error))
    #expect(created.error.contains("[dry-run] container network create net-options_lan"))
  }

  @Test(arguments: [["up"], ["up", "--no-start"], ["up", "--attach", "absent"], ["create"]])
  func allResourcesConvergesWithoutActiveServices(_ command: [String]) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try """
    name: demo
    services:
      inactive:
        image: alpine:3
        profiles: [dev]
        network_mode: none
    networks:
      retained_net: {}
    volumes:
      retained_vol: {}
    """.write(
      to: fixture.directory.appendingPathComponent("compose.yaml"), atomically: true,
      encoding: .utf8)

    let arguments = command + ["--no-build", "--pull=never"]
    let defaultResources = try fixture.invoke(arguments)
    if command.first == "up" {
      #expect(defaultResources.status != 0)
      #expect(defaultResources.error.contains("no service selected"))
    } else {
      #expect(defaultResources.status == 0, Comment(rawValue: defaultResources.error))
    }
    #expect(defaultResources.calls.isEmpty)

    let allResources = ["--all-resources"] + arguments
    let invalid = try fixture.invoke(allResources + ["missing"])
    #expect(invalid.status != 0 && invalid.error.contains("no such service: missing"))
    #expect(invalid.calls.isEmpty)

    let result = try fixture.invoke(allResources)
    try #require(result.status == 0, Comment(rawValue: result.error))
    let changes = result.calls.filter { $0.dropFirst().first != "list" }
    #expect(changes.count == 2)
    #expect(
      changes.contains {
        $0.starts(with: ["network", "create"]) && $0.last == "demo_retained_net"
      })
    #expect(
      changes.contains {
        $0.starts(with: ["volume", "create"]) && $0.last == "demo_retained_vol"
      })
  }

  @Test func assignsOverlappingPublishedPortRanges() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let first = try firstFreeTCPPortInTriplet()
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    let model = """
      services:
        app:
          image: example.invalid/ports
          ports:
            - {target: 80, published: "\(first + 1)-\(first + 2)"}
            - {target: 81, published: "\(first)-\(first + 1)"}
            - {target: 82, published: "\(first)-\(first + 1)"}
            - {target: 83, published: "\(first + 1)", protocol: udp}
      """
    try model.write(to: path, atomically: true, encoding: .utf8)
    let args = ["-p", "ports", "--ansi", "never", "--dry-run", "create"]
    let create = try fixture.invoke(args)
    try #require(create.status == 0, Comment(rawValue: create.error))
    #expect(create.error.contains("[dry-run] container create ports-app-1"))

    let tooNarrow = model.replacingOccurrences(
      of: "\(first + 1)-\(first + 2)", with: "\(first)-\(first + 1)")
    try tooNarrow.write(to: path, atomically: true, encoding: .utf8)
    let unavailable = try fixture.invoke(args)
    #expect(unavailable.status != 0)
    #expect(unavailable.error.contains("no free tcp host port"))
    #expect(!unavailable.error.contains("[dry-run] container create"))
    #expect(
      (create.calls + unavailable.calls).allSatisfy {
        $0.starts(with: ["network", "list"]) || $0.starts(with: ["image", "inspect"])
      })
  }

  @Test func allocatesPublishedPortsAcrossServicesBeforeCreatingTheProject() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let first = try firstFreeTCPPortInTriplet()
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    func preview(_ ports: [String]) throws -> (Int32, String) {
      let services = ports.enumerated().map { index, port in
        "  app\(index): {image: alpine, ports: ['\(port):80']}"
      }
      let model = (["services:"] + services).joined(separator: "\n")
      try Data(model.utf8).write(to: path)
      let result = try fixture.invoke(["-p", "ports", "--ansi", "never", "--dry-run", "up", "-d"])
      return (result.status, result.error)
    }
    let low = "\(first)-\(first + 1)"
    let high = "\(first + 1)-\(first + 2)"
    for ranges in [[low, "\(first)"], ["\(first)", low], [high, low, low], [low, low, high]] {
      let (status, output) = try preview(ranges)
      try #require(status == 0, Comment(rawValue: output))
      for index in ranges.indices {
        #expect(output.contains("container create ports-app\(index)-1"))
      }
    }
    let (status, output) = try preview([low, low, low])
    #expect(status == 1)
    #expect(output.contains("no free tcp host port"))
    #expect(!output.contains("container create"))
  }

  @Test func movesMultipleCompletingServicesOffAPublishedPort() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let first = try firstFreeTCPPortInTriplet()
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    let model = """
      services:
        a: {image: alpine, ports: ['\(first)-\(first + 2):80']}
        b: {image: alpine, command: ['true'], ports: ['\(first + 1):80']}
        c: {image: alpine, command: ['true'], ports: ['\(first)-\(first + 1):81']}
        d: {image: alpine, command: ['true'], ports: ['\(first)-\(first + 1):82']}
        e:
          image: alpine
          ports: ['\(first + 2):80']
          depends_on:
            b: {condition: service_completed_successfully}
            c: {condition: service_completed_successfully}
            d: {condition: service_completed_successfully}
      """
    let arguments = ["-p", "ports", "--ansi", "never", "--dry-run", "up", "-d"]
    try Data(model.utf8).write(to: path)
    let planned = try fixture.invoke(arguments)
    try #require(planned.status == 0, Comment(rawValue: planned.error))
    for service in ["a", "b", "c", "d", "e"] {
      #expect(planned.error.contains("container create ports-\(service)-1"))
    }

    let impossible = model.replacingOccurrences(
      of: "\(first)-\(first + 1):81", with: "\(first):81")
    try Data(impossible.utf8).write(to: path)
    let rejected = try fixture.invoke(arguments)
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("no free tcp host port"))
    #expect(!rejected.error.contains("container create"))
    #expect(!rejected.error.contains("container network create"))
  }

  @Test func reservesTheActualPortsOfStoppedReplicasWithNoRecreate() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let first = try firstFreeTCPPortInTriplet()
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    let model = """
      services:
        a: {image: alpine, ports: ['\(first)-\(first + 1):80']}
        z: {image: alpine, ports: ['\(first + 1):80']}
      """
    try Data(model.utf8).write(to: path)
    try fixture.record(
      "old-name", service: "z", state: "stopped",
      ports: [["hostPort": .int(Int(first)), "containerPort": 80, "proto": "tcp"]])
    let result = try fixture.invoke(["-p", "demo", "--dry-run", "up", "-d", "--no-recreate"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error.contains("container start old-name"))
    #expect(result.error.contains("container create demo-a-1"))
    #expect(!result.error.contains("container create demo-z-1"))
  }

  @Test func movesAnExistingPortBeforeAnEarlierServiceClaimsIt() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let first = try firstFreeTCPPortInTriplet()
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    let model = """
      services:
        a: {image: alpine, ports: ['\(first):80']}
        z: {image: alpine, ports: ['\(first)-\(first + 1):80']}
      """
    try Data(model.utf8).write(to: path)
    try fixture.record(
      "demo-z-1", service: "z", started: true,
      ports: [["hostPort": .int(Int(first)), "containerPort": 80, "proto": "tcp"]])
    let args = ["-p", "demo", "--dry-run", "up", "-d"]
    for suffix in [["--no-recreate"], ["a"]] {
      let rejected = try fixture.invoke(args + suffix)
      #expect(rejected.status == 1 && rejected.error.contains("claimed by both"))
      #expect(!rejected.error.contains("container stop"))
    }
    let result = try fixture.invoke(args)
    try #require(result.status == 0, Comment(rawValue: result.error))
    let stop = try #require(result.error.range(of: "container stop demo-z-1"))
    let start = try #require(result.error.range(of: "container start demo-a-1"))
    #expect(stop.lowerBound < start.lowerBound)
    #expect(result.error.contains("container create demo-z-1"))
  }

  @Test func reservesAPortForRepeatedCompletionDependencies() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let first = try firstFreeTCPPortInTriplet()
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    func configure(_ setup: String, _ web: String) throws {
      let model = """
        services:
          setup: {image: alpine, command: ['true'], ports: ['\(setup):80']}
          web:
            image: alpine
            ports: ['\(web):80']
            depends_on: {setup: {condition: service_completed_successfully}}
        """
      try Data(model.utf8).write(to: path)
    }
    let args = ["-p", "demo", "--dry-run", "up", "-d"]
    let ports: [Value] = [
      ["hostPort": .int(Int(first)), "containerPort": 80, "proto": "tcp"]
    ]
    try fixture.record("demo-setup-1", service: "setup", state: "stopped", ports: ports)
    try fixture.record("demo-web-1", service: "web", started: true, ports: ports)
    let fixed = String(first)
    try configure(fixed, fixed)
    let pinned = try fixture.invoke(args + ["--no-recreate"])
    #expect(pinned.status == 1 && pinned.error.contains("claimed by both"))
    #expect(!pinned.error.contains("container start") && !pinned.error.contains("container stop"))
    let force = try fixture.invoke(args + ["--force-recreate"])
    try #require(force.status == 0, Comment(rawValue: force.error))
    let stop = try #require(force.error.range(of: "container stop demo-web-1"))
    let start = try #require(force.error.range(of: "container start demo-setup-1"))
    #expect(stop.lowerBound < start.lowerBound)
  }

  @Test func automaticPortsSkipReservedNumbersAndDetectExhaustion() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    func bound(_ name: String) throws -> Int {
      var value: CInt = 0
      var size = MemoryLayout.size(ofValue: value)
      try #require(sysctlbyname("net.inet.ip.portrange.\(name)", &value, &size, nil, 0) == 0)
      return Int(value)
    }
    let bounds = try [bound("first"), bound("last")].sorted()
    let first = bounds[0]
    let last = bounds[1]
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    let args = ["-p", "auto", "--dry-run", "up", "-d"]
    for proto in ["tcp", "udp"] {
      let ports = (80...87).map { "'127.0.0.1::\($0)/\(proto)'" }.joined(separator: ", ")
      try Data("services: {web: {image: alpine, ports: [\(ports)]}}".utf8).write(to: path)
      func reserve(through end: Int) throws {
        try fixture.record(
          "unrelated", project: "other", service: "other",
          ports: [
            [
              "hostAddress": "0.0.0.0", "containerPort": 1, "proto": .string(proto),
              "hostPort": .int(first), "count": .int(end - first + 1),
            ]
          ])
      }
      try reserve(through: last - (last - first) / 8)
      let available = try fixture.invoke(args)
      #expect(available.status == 0, Comment(rawValue: available.error))
      #expect(available.error.contains("container start auto-web-1"))
      try reserve(through: last)
      let full = try fixture.invoke(args)
      #expect(full.status == 1 && full.error.contains("no free \(proto) host port"))
      #expect(!full.error.contains("container create"))
    }
  }

  private func firstFreeTCPPortInTriplet() throws -> UInt16 {
    func bind(_ port: UInt16) throws -> CInt? {
      let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
      try #require(fd >= 0)
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = port.bigEndian
      let length = socklen_t(address.sin_len)
      let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, length) == 0
        }
      }
      guard bound else {
        Darwin.close(fd)
        return nil
      }
      return fd
    }

    for _ in 0..<20 {
      let port = UInt16.random(in: 30_000...39_999)
      guard let first = try bind(port) else { continue }
      defer { Darwin.close(first) }
      guard let second = try bind(port + 1) else { continue }
      defer { Darwin.close(second) }
      guard let third = try bind(port + 2) else { continue }
      Darwin.close(third)
      return port
    }
    throw ComposeError("could not find three consecutive free TCP ports for the test")
  }

  @available(macOS 26, *)
  @Test func bridgeHostBindingAppliesToServiceAndOneOffPorts() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      """
      services:
        web:
          image: alpine:3.23
          command: ['true']
          ports: ['41000:80', '0.0.0.0:41001:81', '82']
      networks:
        default:
          driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.1'}
      """.utf8
    ).write(to: path)
    try fixture.record(
      "demo-web-1", service: "web", state: "stopped",
      ports: [
        ["hostAddress": "127.0.0.1", "hostPort": 41002, "containerPort": 82, "proto": "tcp"]
      ])
    let created = try fixture.invoke(["-p", "demo", "create", "--force-recreate"])
    try #require(created.status == 0, Comment(rawValue: created.error))
    let create = try #require(created.calls.first { $0.first == "create" })
    #expect(
      publications(create) == [
        "127.0.0.1:41000:80/tcp", "0.0.0.0:41001:81/tcp", "127.0.0.1:41002:82/tcp",
      ])

    let run = try fixture.invoke([
      "-p", "demo", "run", "--rm", "-T", "--no-deps", "-p", "41003:83",
      "-p", "127.0.0.2:41004:84", "web",
    ])
    try #require(run.status == 0, Comment(rawValue: run.error))
    let oneOff = try #require(run.calls.first { $0.first == "run" })
    #expect(publications(oneOff) == ["127.0.0.1:41003:83/tcp", "127.0.0.2:41004:84/tcp"])
  }

  @available(macOS 26, *)
  @Test(arguments: [
    "interface_name: eth2",
    "driver_opts: {com.docker.network.endpoint.ifname: eth2}",
    "interface_name: eth2, driver_opts: {com.docker.network.endpoint.ifname: eth0}",
  ])
  func interfaceNamesChooseNativeSlotsWithoutChangingTheMACPriority(_ request: String) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      """
      services:
        web:
          image: alpine:3.23
          mac_address: 02:42:ac:11:00:02
          ports: ['41000:80']
          networks:
            front: {priority: 100, \(request)}
            back: {}
            egress: {interface_name: eth0}
      networks:
        front:
          driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.1'}
        egress:
          driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.2'}
        back: {}
      """.utf8
    ).write(to: path)
    for command in [["create"], ["run", "--rm", "-T", "--service-ports", "--no-deps", "web"]] {
      let result = try fixture.invoke(["-p", "demo", "-f", path.path] + command)
      try #require(result.status == 0, Comment(rawValue: result.error))
      let launch = try #require(result.calls.first { $0.first == command.first })
      let networks = zip(launch, launch.dropFirst()).compactMap { $0 == "--network" ? $1 : nil }
      #expect(networks == ["demo_egress", "demo_back", "demo_front,mac=02:42:ac:11:00:02"])
      #expect(publications(launch) == ["127.0.0.2:41000:80/tcp"])
    }
  }

  @available(macOS 26, *)
  @Test func fillsUnassignedInterfacesAroundAPinnedNetwork() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      """
      services:
        web:
          image: alpine:3.23
          mac_address: 02:42:ac:11:00:03
          ports: ['41000:80']
          networks:
            front: {priority: 100, interface_name: eth1}
            back: {}
            egress: {gw_priority: 2}
      networks:
        front: {}
        back: {internal: true}
        egress:
          driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.2'}
      """.utf8
    ).write(to: path)
    let result = try fixture.invoke(["-p", "demo", "-f", path.path, "create"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let launch = try #require(result.calls.first { $0.first == "create" })
    let networks = zip(launch, launch.dropFirst()).compactMap { $0 == "--network" ? $1 : nil }
    #expect(networks == ["demo_egress", "demo_front,mac=02:42:ac:11:00:03", "demo_back"])
    #expect(publications(launch) == ["127.0.0.2:41000:80/tcp"])
  }

  @available(macOS 26, *)
  @Test(arguments: [
    "interface_name: eth0",
    "driver_opts: {com.docker.network.endpoint.ifname: eth0}",
  ])
  func rejectsAnInterfaceNameForAnUnknownRuntimeBeforeCreatingResources(_ request: String) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      """
      services:
        app:
          image: alpine:3.23
          runtime: custom-handler
          networks:
            default: {\(request)}
      """.utf8
    ).write(to: path)
    let result = try fixture.invoke(["-p", "demo", "-f", path.path, "create"])
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains("Apple Linux runtime"))
    #expect(
      !result.calls.contains { $0.first == "create" || $0.starts(with: ["network", "create"]) })
  }

  @available(macOS 26, *)
  @Test func rejectsOtherEndpointDriverOptionsBeforeCreatingResources() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      """
      services:
        app:
          image: alpine:3.23
          networks:
            default:
              driver_opts:
                com.docker.network.endpoint.ifname: eth0
                com.example.unknown: value
      """.utf8
    ).write(to: path)
    let result = try fixture.invoke(["-p", "demo", "-f", path.path, "create"])
    #expect(result.status == 1, Comment(rawValue: result.error))
    #expect(result.error.contains("networks.default.driver_opts.com.example.unknown"))
    #expect(
      !result.calls.contains { $0.first == "create" || $0.starts(with: ["network", "create"]) })
  }

  @available(macOS 26, *)
  @Test(arguments: [
    ("eth0", "eth0", "", "", "interface_name"),
    ("eth1", "eth0", "gw_priority: 2", "", "gateway"),
    ("eth0", "eth1", "", "internal: true", "gateway"),
    ("en0", "eth1", "", "", "interface_name"),
    ("eth02", "eth0", "", "", "interface_name"),
    ("eth-1", "eth0", "", "", "interface_name"),
    ("eth+1", "eth0", "", "", "interface_name"),
    ("eth2", "eth0", "", "", "interface_name"),
  ])
  func invalidInterfaceAssignmentsRejectBeforeMutation(
    first: String, second: String, settings: String, network: String, diagnostic: String
  ) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      """
      services:
        web:
          image: alpine:3.23
          networks:
            front: {interface_name: \(first), \(settings)}
            back: {interface_name: \(second)}
      networks:
        front: {\(network)}
        back: {}
      """.utf8
    ).write(to: path)
    let result = try fixture.invoke(["-p", "demo", "-f", path.path, "create"])
    #expect(
      result.status != 0 && result.error.contains(diagnostic), Comment(rawValue: result.error))
    #expect(
      !result.calls.contains { $0.first == "create" || $0.starts(with: ["network", "create"]) })
  }

  @available(macOS 26, *)
  @Test func bridgeHostBindingUsesGatewayPriorityAndRejectsAnAmbiguousDefault() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("compose.yaml")
    func create(priority: Int, port: String) throws -> (
      status: Int32, error: String, calls: [[String]]
    ) {
      try Data(
        """
        services:
          web:
            image: alpine:3.23
            ports: ['\(port)']
            networks:
              front: {priority: 100}
              egress: {gw_priority: \(priority)}
        networks:
          front:
            driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.1'}
          egress:
            driver_opts: {com.docker.network.bridge.host_binding_ipv4: '127.0.0.2'}
        """.utf8
      ).write(to: path)
      let result = try fixture.invoke(["-p", "demo", "create"])
      return (result.status, result.error, result.calls)
    }

    let preferred = try create(priority: 1, port: "41000:80")
    try #require(preferred.status == 0, Comment(rawValue: preferred.error))
    let preferredCreate = try #require(preferred.calls.first { $0.first == "create" })
    #expect(publications(preferredCreate) == ["127.0.0.2:41000:80/tcp"])

    let ambiguous = try create(priority: 0, port: "41000:80")
    #expect(ambiguous.status != 0)
    #expect(ambiguous.error.contains("conflicting default port bindings"))
    #expect(
      !ambiguous.calls.contains { $0.first == "create" || $0.starts(with: ["network", "create"]) })

    let explicit = try create(priority: 0, port: "127.0.0.1:41000:80")
    try #require(explicit.status == 0, Comment(rawValue: explicit.error))
    let explicitCreate = try #require(explicit.calls.first { $0.first == "create" })
    #expect(publications(explicitCreate) == ["127.0.0.1:41000:80/tcp"])
  }

  private func publications(_ arguments: [String]) -> [String] {
    zip(arguments, arguments.dropFirst()).compactMap { flag, value in
      flag == "--publish" ? value : nil
    }
  }

  @Test func attachesOnlyNewOutputFromOneRunningReplica() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    try fixture.record("demo-web-2", service: "web", index: 2, started: true)
    try fixture.record("demo-other-1", project: "other", service: "web")
    let result = try fixture.invoke([
      "-p", "demo", "attach", "--no-stdin", "--index", "2", "--sig-proxy=false", "web",
    ])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.calls == [["logs", "-n", "0", "--follow", "demo-web-2"]])
    #expect(result.output == "output for demo-web-2")
    let dry = try fixture.invoke(["-p", "demo", "--dry-run", "attach", "--no-stdin", "web"])
    #expect(dry.status != 0 && dry.calls.isEmpty && dry.output.isEmpty)
    #expect(dry.error.contains("interactive run is not supported in dry-run mode"))
    let explicitInput = try fixture.invoke(["-p", "demo", "attach", "--no-stdin=false", "web"])
    #expect(explicitInput.status == 0 && explicitInput.output == "output for demo-web-1")
    #expect(explicitInput.calls == [["logs", "-n", "0", "--follow", "demo-web-1"]])
    let keys = try fixture.invoke(["-p", "demo", "attach", "--detach-keys=ctrl-q", "web"])
    #expect(keys.status == 0 && keys.output == explicitInput.output)
    #expect(keys.calls == explicitInput.calls)

    try Data("services: {web: {image: alpine}}".utf8)
      .write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    let first = ["-p", "demo", "-f", "compose.yaml"]
    let attach = try fixture.invoke(first + ["attach", "--no-stdin", "--index=0", "web", "extra"])
    #expect(attach.status == 0 && attach.output == "output for demo-web-1")
    let export = try fixture.invoke(first + ["export", "--index=-1", "web", "extra"])
    #expect(export.status == 0 && export.calls == [["export", "demo-web-1"]])
  }

  @Test func emptyExportOutputRestoresStandardOutput() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let arguments = ["-p", "demo", "export", "--output=archive.tar"]
    let file = try fixture.invoke(arguments + ["web"])
    #expect(file.status == 0, Comment(rawValue: file.error))
    #expect(file.calls == [["export", "--output", "archive.tar", "demo-web-1"]])

    let standardOutput = try fixture.invoke(arguments + ["--output=", "web"])
    #expect(standardOutput.status == 0, Comment(rawValue: standardOutput.error))
    #expect(standardOutput.calls == [["export", "demo-web-1"]])
  }

  @Test func resolvesAndValidatesAttachDetachKeysWithoutStdin() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    func configure(_ folder: String, keys: String) throws -> URL {
      let directory = fixture.directory.appendingPathComponent(folder)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let config = try JSONEncoder().encode(["detachKeys": keys])
      try config.write(to: directory.appendingPathComponent("config.json"))
      return directory
    }
    _ = try configure(".docker", keys: "ctrl-A")
    let override = try configure("docker-override", keys: "ctrl-q,")
    let arguments = ["-p", "demo", "attach", "--no-stdin"]

    let cases: [(config: String?, flags: [String], keys: String, invalid: String)] = [
      (nil, [], "ctrl-A", "ctrl-A"),
      ("", [], "ctrl-A", "ctrl-A"),
      ("docker-override", [], "ctrl-q,", ""),
      (override.path, ["--detach-keys="], "ctrl-q,", ""),
      (override.path, ["--detach-keys=ctrl-a,ctrl-?"], "ctrl-a,ctrl-?", "ctrl-?"),
    ]
    for (config, flags, keys, invalid) in cases {
      let result = try fixture.invoke(arguments + flags + ["web"], dockerConfig: config)
      #expect(result.status == 1)
      #expect(
        result.error.contains("invalid detach keys (\(keys)): Unknown character: '\(invalid)'"))
      #expect(result.calls.isEmpty && result.output.isEmpty)
    }

    let valid = #"a,DEL,ctrl-@,ctrl-[,ctrl-\,ctrl-],ctrl-^,ctrl-_"#
    let explicit = try fixture.invoke(
      arguments + ["--detach-keys=\(valid)", "web"], dockerConfig: override.path)
    #expect(explicit.status == 0, Comment(rawValue: explicit.error))
    #expect(explicit.output == "output for demo-web-1")

    _ = try configure("docker-override", keys: valid)
    let configured = try fixture.invoke(arguments + ["web"], dockerConfig: override.path)
    #expect(configured.status == 0, Comment(rawValue: configured.error))
    #expect(configured.output == "output for demo-web-1")

    _ = try configure("docker-override", keys: "")
    let defaults = try fixture.invoke(arguments + ["web"], dockerConfig: override.path)
    #expect(defaults.status == 0, Comment(rawValue: defaults.error))
    #expect(defaults.output == "output for demo-web-1")
  }

  @Test(arguments: [
    (false, true, SIGALRM, "ALRM", false, Int32(0)),
    (false, true, SIGUSR1, "USR1", true, Int32(0)),
    (true, true, SIGUSR1, nil, false, Int32(0)),
    (false, false, SIGUSR1, nil, false, Int32(0)),
    (false, true, SIGINT, "INT", false, Int32(130)),
    (true, true, SIGTERM, nil, false, Int32(143)),
  ])
  func attachSignalsFollowTargetTTYAndProxyPolicy(
    _ terminal: Bool, _ proxy: Bool, _ number: Int32, _ forwarded: String?, _ reject: Bool,
    _ status: Int32
  ) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let id = "demo-web-1"
    try fixture.record(id, service: "web", started: true, terminal: terminal)
    let ready = fixture.directory.appendingPathComponent("signal-log-ready")
    let release = fixture.directory.appendingPathComponent("signal-log-release")
    let request = fixture.directory.appendingPathComponent("signal-proxy-request")
    let output = fixture.directory.appendingPathComponent("signal-log-output")
    let diagnostic = fixture.directory.appendingPathComponent("signal-log-diagnostic")
    for file in [output, diagnostic] { try Data().write(to: file) }
    if reject {
      try Data().write(to: fixture.directory.appendingPathComponent("reject-signal-proxy"))
    }
    try #"""
    alarm 12;
    open my $ready, '>', 'signal-log-ready' or die $!;
    close $ready or die $!;
    until (-f 'signal-log-release') { select undef, undef, undef, 0.025; }
    print "tail after signal\n";
    """#.write(
      to: fixture.directory.appendingPathComponent("log-worker.pl"), atomically: true,
      encoding: .utf8)
    let child = fixture.command([
      "-p", "demo", "attach", "--no-stdin", "--sig-proxy=\(proxy)", "web",
    ])
    let stdout = try FileHandle(forWritingTo: output)
    let stderr = try FileHandle(forWritingTo: diagnostic)
    defer {
      try? stdout.close()
      try? stderr.close()
    }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = stdout
    child.standardError = stderr
    let exited = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in exited.signal() }
    try child.run()
    defer {
      try? Data().write(to: release)
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
    }
    let files = FileManager.default
    let tick = DispatchSemaphore(value: 0)
    func waitForFile(_ file: URL) throws {
      let deadline = DispatchTime.now() + .seconds(4)
      while !files.fileExists(atPath: file.path), child.isRunning, DispatchTime.now() < deadline {
        _ = tick.wait(timeout: .now() + .milliseconds(20))
      }
      try #require(files.fileExists(atPath: file.path))
    }
    try waitForFile(ready)
    try #require(kill(child.processIdentifier, number) == 0)
    if forwarded != nil && status == 0 { try waitForFile(request) }
    if status == 0 {
      try #require(exited.wait(timeout: .now() + .milliseconds(300)) == .timedOut)
      try Data().write(to: release)
    }
    try #require(exited.wait(timeout: .now() + .seconds(5)) == .success)
    #expect(child.terminationReason == .exit && child.terminationStatus == status)
    if let forwarded {
      let arguments = try String(contentsOf: request, encoding: .utf8)
      #expect(arguments == "kill\n--signal\n\(forwarded)\n--\n\(id)\n")
    } else {
      #expect(!files.fileExists(atPath: request.path))
    }
    if status == 0 {
      #expect(try String(contentsOf: output, encoding: .utf8) == "tail after signal\n")
    }
    let error = try String(contentsOf: diagnostic, encoding: .utf8)
    if reject {
      #expect(error.contains("guest stopped during signal delivery"))
    } else {
      #expect(error.isEmpty, Comment(rawValue: error))
    }
  }

  @Test(arguments: ["attach", "logs", "plain logs", "timed logs"], [Int32(0), 61, 130, 143])
  func nativeLogReadersReleaseTheirDescendants(_ command: String, _ status: Int32) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let stopped = command == "timed logs"
    try fixture.record(
      "demo-web-1", service: "web", state: stopped ? "stopped" : "running", started: !stopped)
    let arguments: [String]
    switch command {
    case "attach":
      arguments = ["attach", "--no-stdin", "--sig-proxy=false", "web"]
    case "plain logs":
      arguments = ["logs", "web"]
    case "timed logs":
      let until = ISO8601DateFormatter().string(from: Date().addingTimeInterval(4))
      arguments = ["logs", "--follow", "--until", until, "web"]
    default:
      arguments = ["logs", "--follow", "web"]
    }
    try expectNativeWorkersReleased(fixture, arguments, worker: "log-worker.pl", status: status)
  }

  @Test(arguments: ["wait", "attach"], [SIGINT, SIGTERM])
  func firstContainerListCancellationReleasesDescendants(_ command: String, _ signal: Int32) throws
  {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let waiting = command == "wait"
    try fixture.record(
      "demo-web-1", service: "web", state: waiting ? "stopped" : "running", started: true,
      exitCode: waiting ? 0 : nil)
    try fixture.record("demo-keep-1", service: "keep", started: true)
    let records = ["demo-web-1", "demo-keep-1"].map {
      fixture.directory.appendingPathComponent("records/\($0).json")
    }
    let before = try records.map { try Data(contentsOf: $0) }
    let arguments =
      waiting
      ? ["wait", "--down-project", "web"]
      : ["attach", "--no-stdin", "--sig-proxy=false", "web"]
    try expectNativeWorkersReleased(
      fixture, arguments, worker: "list-worker.pl", status: 128 + signal)

    #expect(try records.map { try Data(contentsOf: $0) } == before)
    let calls = fixture.directory.appendingPathComponent("calls")
    #expect(try FileManager.default.contentsOfDirectory(atPath: calls.path).isEmpty)
  }

  @Test(arguments: ["attach", "logs", "follow"], [SIGINT, SIGTERM])
  func nativeLogReadersReleaseTheirDescendantsOnConcurrentExit(_ mode: String, _ signal: Int32)
    throws
  {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    let arguments =
      switch mode {
      case "attach": ["attach", "--no-stdin", "--sig-proxy=false", "web"]
      case "follow": ["logs", "--follow", "web"]
      default: ["logs", "web"]
      }
    try expectNativeWorkersReleased(
      fixture, arguments, worker: "log-worker.pl",
      status: 128 + signal, concurrentExit: true)
  }

  @Test(arguments: [Int32(0), 42, 130, 143], [false, true])
  func stopAndWaitReleasePreStopHookDescendants(_ status: Int32, direct: Bool) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try """
    name: demo
    services:
      task: {image: alpine:3, network_mode: none}
      keep:
        image: alpine:3
        network_mode: none
        pre_stop: [{command: [fixture-pre-stop]}]
    """.write(
      to: fixture.directory.appendingPathComponent("compose.yaml"), atomically: true,
      encoding: .utf8)
    try fixture.record("demo-task-1", service: "task", state: "stopped", started: true, exitCode: 0)
    try fixture.record("demo-keep-1", service: "keep", started: true)
    let keep = fixture.directory.appendingPathComponent("records/demo-keep-1.json")
    let before = try Data(contentsOf: keep)

    let command = direct ? ["stop", "keep"] : ["wait", "--down-project", "task"]
    let arguments = ["-f", "compose.yaml"] + command
    try expectNativeWorkersReleased(
      fixture, arguments, worker: "pre-stop-worker.pl", status: status)

    if status == 0 && direct {
      let record = try Value.parseJSON(String(contentsOf: keep, encoding: .utf8))
      #expect(record["status"]["state"] == "stopped")
    } else if status == 0 {
      #expect(!FileManager.default.fileExists(atPath: keep.path))
    } else {
      #expect(try Data(contentsOf: keep) == before)
    }
  }

  private func expectNativeWorkersReleased(
    _ fixture: OperationsFixture, _ arguments: [String], worker: String, status: Int32,
    concurrentExit: Bool = false
  ) throws {
    let gate = fixture.directory.appendingPathComponent("native-worker-release")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let ready = fixture.directory.appendingPathComponent("native-worker-ready")
    let release = fixture.directory.appendingPathComponent("native-leader-release")
    defer {
      try? "0".write(to: release, atomically: true, encoding: .utf8)
      closeFixturePipe(gate)
    }
    try #"""
    use strict;
    use warnings;
    use Fcntl qw(O_RDWR);
    use IO::Socket::INET;
    alarm 25;
    my $helper = fork // die "fork: $!";
    if ($helper) {
      until (-f 'native-leader-release') {
        exit 90 unless -f $0;
        select undef, undef, undef, 0.025;
      }
      open my $release, '<', 'native-leader-release' or die $!;
      exit int(<$release>);
    }
    alarm 25;
    my $listener = fork // die "fork: $!";
    if ($listener) {
      waitpid($listener, 0);
      exit;
    }
    alarm 25;
    sysopen my $gate, 'native-worker-release', O_RDWR or die $!;
    my $server = IO::Socket::INET->new(
      LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1
    ) or die $!;
    open my $ready, '>', 'native-worker-ready.new' or die $!;
    print $ready join(' ', $server->sockport(), getppid(), $$), "\n";
    close $ready or die $!;
    rename 'native-worker-ready.new', 'native-worker-ready' or die $!;
    scalar <$gate>;
    """#.write(
      to: fixture.directory.appendingPathComponent(worker), atomically: true, encoding: .utf8)
    let peerInput = Pipe()
    let peer = Process()
    peer.executableURL = URL(fileURLWithPath: "/bin/cat")
    peer.standardInput = peerInput
    peer.standardOutput = FileHandle.nullDevice
    try peer.run()
    defer {
      if peer.isRunning { kill(peer.processIdentifier, SIGKILL) }
      try? peerInput.fileHandleForWriting.close()
      peer.waitUntilExit()
    }
    let child = fixture.command(["-p", "demo"] + arguments)
    let diagnostic = fixture.directory.appendingPathComponent("worker-diagnostic")
    try Data().write(to: diagnostic)
    let errors = try FileHandle(forWritingTo: diagnostic)
    defer { try? errors.close() }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = errors
    let exited = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in exited.signal() }
    try child.run()
    defer {
      if child.isRunning {
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
      }
    }
    let poll = DispatchSemaphore(value: 0)
    let readyDeadline = DispatchTime.now() + .seconds(5)
    while !FileManager.default.fileExists(atPath: ready.path), DispatchTime.now() < readyDeadline {
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    }
    let fields = try String(contentsOf: ready, encoding: .utf8).split(
      whereSeparator: \.isWhitespace)
    let port = try #require(fields.first.flatMap { UInt16($0) })
    let pids = fields.dropFirst().compactMap { pid_t($0) }
    try #require(port > 0 && fields.count == 3 && Set(pids).count == 2)
    try #require(pids.allSatisfy { $0 > 1 && kill($0, 0) == 0 })

    let socketFD = socket(AF_INET, SOCK_STREAM, 0)
    try #require(socketFD >= 0)
    defer { close(socketFD) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    func bindListener() -> Int32 {
      withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
    try #require(bindListener() == -1 && errno == EADDRINUSE)
    try #require(peer.isRunning)
    if concurrentExit {
      let leader = getpgid(pids[0])
      try #require(leader > 1 && leader != child.processIdentifier)
      let finished = DispatchSemaphore(value: 0)
      let source = DispatchSource.makeProcessSource(identifier: leader, eventMask: .exit)
      source.setEventHandler { finished.signal() }
      source.activate()
      defer { source.cancel() }
      try #require(kill(child.processIdentifier, SIGSTOP) == 0)
      defer { kill(child.processIdentifier, SIGCONT) }
      try #require(kill(child.processIdentifier, status - 128) == 0)
      try "0".write(to: release, atomically: true, encoding: .utf8)
      try #require(finished.wait(timeout: .now() + .seconds(5)) == .success)
    } else if status == 130 || status == 143 {
      try #require(kill(child.processIdentifier, status == 130 ? SIGINT : SIGTERM) == 0)
    } else {
      try "\(status)".write(to: release, atomically: true, encoding: .utf8)
    }
    try #require(exited.wait(timeout: .now() + .seconds(6)) == .success)
    let details = try String(contentsOf: diagnostic, encoding: .utf8)
    #expect(
      child.terminationStatus == status && child.terminationReason == .exit,
      "Expected exit \(status), got \(child.terminationStatus) (\(child.terminationReason)): \(details)"
    )
    let workersDeadline = DispatchTime.now() + .seconds(2)
    func workersExited() -> Bool {
      pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
    }
    while !workersExited(), DispatchTime.now() < workersDeadline {
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    }
    #expect(workersExited(), "Native workers still alive: \(pids)")
    #expect(bindListener() == 0)
    #expect(peer.isRunning)
  }

  @Test func attachmentEndsWhenTheReplicaStops() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    try fixture.record(
      "demo-web-1", service: "web", state: "stopped", started: true,
      destination: "stopped-on-follow")
    let result = try fixture.invoke(["-p", "demo", "attach", "--no-stdin", "web"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "output for demo-web-1")
    let stopped = try fixture.invoke(["-p", "demo", "attach", "--no-stdin", "web"])
    #expect(stopped.status != 0 && stopped.calls.isEmpty)
  }

  @Test func psFormatsSelectedFieldsAndCustomTablesWithoutLeakingOtherColumns() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let flags = ["-p", "demo", "ps", "-a", "--format"]
    let columns = #"table {{.Names}}\t{{.ExitCode}}\t{{.Health}}\t{{.LocalVolumes}}"#
    let empty = try fixture.invoke(flags + [columns])
    try #require(empty.status == 0, Comment(rawValue: empty.error))
    #expect(empty.output == "NAMES     EXIT CODE   HEALTH    LOCAL VOLUMES\n")
    let allNewColumns =
      "table {{.Names}}|{{.ExitCode}}|{{.Health}}|{{.Publishers}}|{{.Mounts}}|{{.LocalVolumes}}|{{.Networks}}"
    let header = "NAMES|EXIT CODE|HEALTH|PUBLISHERS|MOUNTS|LOCAL VOLUMES|NETWORKS\n"
    let emptyFullTable = try fixture.invoke(flags + [allNewColumns])
    #expect(emptyFullTable.status == 0 && emptyFullTable.output == header)
    try fixture.record("demo-web-1", service: "web", started: true)
    try fixture.record("demo-task-1", service: "task", state: "stopped", started: true, exitCode: 3)
    let populated = try fixture.invoke(flags + [allNewColumns, "web"])
    #expect(populated.status == 0 && populated.output == header + "demo-web-1|0||[]||0|\n")
    let simple = try fixture.invoke(flags + ["{{.Service}} health={{.Health}} exit={{.ExitCode}}"])
    #expect(simple.output == "task health= exit=3\nweb health= exit=0\n")
    let text = try fixture.invoke(
      flags + [#"{{.Name | upper}} {{.Label "com.docker.compose.service"}} {{json .State}}"#])
    #expect(text.output == "DEMO-TASK-1 task \"exited\"\nDEMO-WEB-1 web \"running\"\n")
    let table = try fixture.invoke(flags + [#"table {{.Service}}\t{{upper .State}}"#])
    #expect(table.output == "SERVICE   STATE\ntask      EXITED\nweb       RUNNING\n")
    let json = try fixture.invoke(flags + ["{{json .}}", "task"])
    #expect(try Value.parseJSON(json.output)["ExitCode"] == 3)
    for invalid in ["{{.Unknown}}", "{{.Name", "{{range .Name}}{{.}}{{end}}"] {
      let failure = try fixture.invoke(flags + [invalid])
      #expect(failure.status != 0 && failure.output.isEmpty && !failure.error.isEmpty)
    }
  }

  @Test func psTruncatesWideCommandsAndMountsToTheirDisplayWidth() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let wide = "\u{754c}"
    let ellipsis = "\u{2026}"
    let command = String(repeating: wide, count: 11)
    let mount = "/" + String(repeating: wide, count: 8)
    try fixture.record(
      "demo-web-1", service: "web", mounts: [["source": .string(mount)]], executable: command)
    let flags = ["-p", "demo", "ps", "--format", "{{.Command}}|{{.Mounts}}"]
    let truncated = try fixture.invoke(flags)
    let shortCommand = String(repeating: wide, count: 9) + ellipsis
    let shortMount = "/" + String(repeating: wide, count: 6) + ellipsis
    #expect(truncated.status == 0 && truncated.output == "\"\(shortCommand)\"|\(shortMount)\n")
    let full = try fixture.invoke(flags + ["--no-trunc"])
    #expect(full.status == 0 && full.output == "\"\(command)\"|\(mount)\n")
  }

  @Test func psFormatsGoControlFlowPipelinesAndPublisherFields() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web",
      ports: [
        ["hostAddress": "::1", "hostPort": 8080, "containerPort": 80, "proto": "tcp"],
        ["hostAddress": "127.0.0.1", "hostPort": 8443, "containerPort": 443, "proto": "tcp"],
      ])
    try fixture.record("demo-task-1", service: "task", state: "stopped", exitCode: 3)
    let flags = ["-p", "demo", "ps", "-a", "--format"]
    let format = #"""
      {{- $root := . -}}
      {{- if eq .State "running" -}}
        {{- with .Publishers -}}
          {{- $last := 0 -}}
          {{- range $i, $port := . -}}
            {{- if $i}},{{end -}}
            {{- $last = $port.TargetPort -}}
            {{- printf "%s/%s:%04d=%s" $root.Service ($.Name | upper) $port.TargetPort .HostPort -}}
          {{- end -}}
          {{- printf ";last=%d" $last -}}
        {{- else with .Ports -}}
          {{- . -}}
        {{- else -}}
          unbound
        {{- end -}}
      {{- else if and .ExitCode (ne .Service "web") -}}
        {{- printf "%s:failed(%d)" (join (split .Name "-") "/") .ExitCode -}}
      {{- else -}}
        idle
      {{- end -}}
      """#
    let result = try fixture.invoke(flags + [format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output
        == "demo/task/1:failed(3)\nweb/DEMO-WEB-1:0080=[::1]:8080,web/DEMO-WEB-1:0443=127.0.0.1:8443;last=443\n"
    )

    let alternative = try fixture.invoke(
      flags + [#"{{range .Publishers}}{{.URL}}{{else}}{{.Name}}:none{{end}}"#, "task"])
    #expect(alternative.status == 0 && alternative.output == "demo-task-1:none\n")
    let nested = try fixture.invoke(
      flags + [
        #"{{(index .Publishers 0).URL}} {{index (split .Name "-") 1}} {{slice .Name 0 4}} {{json (index .Publishers 0).TargetPort}}"#,
        "web",
      ])
    #expect(nested.status == 0 && nested.output == "::1 web demo 80\n")
  }

  @Test func psFormatsDockerObjectsAndMissingHeaders() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web",
      ports: [["hostAddress": "127.0.0.1", "hostPort": 8080, "containerPort": 80]],
      labels: ["com.docker.compose.engine": "apple"],
      mounts: [["source": "/mnt/very-long-source", "destination": "/mount"]])
    let arguments = ["-p", "demo", "ps"]
    let format =
      #"{{printf "%T" .}}|{{json .Header}}|{{json .FullHeader}}|{{json .FieldsUsed}}|{{.Size}}|{{json .FieldsUsed}}|{{.CreatedAt}}|{{.Mounts}}|{{json .Publishers}}"#
    let result = try fixture.invoke(arguments + ["--format", format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output
        == #"*formatter.ContainerContext|null|null|null|0B|{"Size":{}}|2025-12-31 23:59:59 +0000 UTC|/mnt/very-long…|[{"URL":"127.0.0.1","TargetPort":80,"PublishedPort":8080,"Protocol":"tcp"}]"#
        + "\n")
    let nilFields = try fixture.invoke(
      arguments + [
        "--format",
        #"{{.Header}}|{{.FullHeader}}|{{index .FieldsUsed "missing"}}|{{.Size}}|{{.FieldsUsed.Size}}"#,
      ])
    #expect(nilFields.output == "<no value>|<no value>|<no value>|0B|{}\n")
    let fullMount = try fixture.invoke(arguments + ["--no-trunc", "--format", "{{.Mounts}}"])
    #expect(fullMount.status == 0 && fullMount.output == "/mnt/very-long-source\n")
    let table = try fixture.invoke(
      arguments + ["--format", #"table {{.Name}}\t{{.ExitCode}}\t{{json .FullHeader}}"#])
    #expect(table.output == "NAME         EXIT CODE   \ndemo-web-1   0           null\n")
    let standard = try fixture.invoke(arguments)
    #expect(
      standard.status == 0
        && standard.output.split(separator: "\n").first?.hasSuffix("ENGINE") == true)
    #expect(standard.output.hasSuffix("apple\n"))
  }

  @Test func psSupportsNamedTemplatesTrimAndShortCircuiting() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let format = #"""
      {{- define "service" -}}
        {{ printf "%[2]s %#[1]x" 31 ($.Service | title) }}
      {{- end -}}
      name:   {{- /* "}}" is text in a comment */ -}}  {{ template "service" . }}
      /{{or true .Unknown}}/{{and false .Unknown}}/{{printf "%q" "literal }}"}}
      {{- range $i := 5}}
        {{- if eq $i 1}}{{continue}}{{end -}}
        {{- if eq $i 3}}{{break}}{{end -}}
        {{- $i -}}
      {{- end -}}
      """#
    let result = try fixture.invoke(flags + [format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "name:Web 0x1f\n/true/false/\"literal }}\"02\n")
    let numeric = try fixture.invoke(
      flags + [
        #"{{printf "%#08x %.2e %G %T" 32 1e-5 1e+7 (index .Name 0)}}"#
      ])
    #expect(numeric.status == 0 && numeric.output == "0x00000020 1.00e-05 1E+07 uint8\n")
    let escaping = try fixture.invoke(
      flags + [#"{{js "\u2028\u2029"}} {{printf "%x %#U" 1.0 -1}}"#])
    #expect(
      escaping.status == 0 && escaping.output == "\\u2028\\u2029 0x1p+00 U+FFFFFFFFFFFFFFFF\n")
    let literal = try fixture.invoke(flags + ["constant"])
    #expect(literal.status == 0 && literal.output == "constant\n")
  }

  @Test func psConsumesBreakInNestedRangeElseAndPropagatesContinue() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let format = #"""
      {{- range 3 -}}
        {{- . -}}
        {{- range 0 -}}
        {{- else -}}
          {{- if true}}{{break}}{{end -}}
          unreachable
        {{- end -}}
        x
      {{- end -}}|
      {{- range 3 -}}
        {{- . -}}
        {{- range 0 -}}
        {{- else -}}
          {{- continue -}}
        {{- end -}}
        unreachable
      {{- end -}}
      """#
    let result = try fixture.invoke(flags + [format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "0x1x2x|012\n")

    let invalid = try fixture.invoke(flags + ["{{range 0}}{{else}}{{break}}{{end}}"])
    #expect(invalid.status != 0 && invalid.output.isEmpty)
  }

  @Test func psQuotesControlCharactersInCommandOutput() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web", arguments: ["echo", "line\t<&> and\nback\\slash\u{1b}"])
    let result = try fixture.invoke(["-p", "demo", "ps", "--no-trunc", "--format", "{{.Command}}"])
    #expect(result.status == 0)
    #expect(result.output == #""echo 'line\t<&> and\nback\\slash\x1b'""# + "\n")
  }

  @Test func psAcceptsTrailingPipesInTemplateActions() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let arguments = ["-p", "demo", "ps", "--format"]
    let result = try fixture.invoke(
      arguments + ["{{.Name | }}|{{(.Service | ) | upper |}}"])
    #expect(result.status == 0 && result.output == "demo-web-1|WEB\n")
  }

  @Test func psKeepsBindingsFromInvocationsAndReslicesToCapacity() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let format = #"""
      {{- define "name"}}{{.}}{{end -}}
      {{- template "name" $name := .Name -}}/
      {{- block "service" $service := .Service}}{{. | upper}}{{end -}}/
      {{- $name -}}:{{- $service -}}/
      {{- $prefix := slice (split .Name "-") 0 1 -}}
      {{- join (slice $prefix 1 3) "/" -}}/
      {{- if false}}{{$unassigned = .Name}}{{end -}}
      {{- print 2.0 ":" 1e7 -}}
      """#
    let result = try fixture.invoke(["-p", "demo", "ps", "--format", format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "demo-web-1/WEB/demo-web-1:web/web/1/2:1e+07\n")
  }

  @Test func psUsesTheEmptyTemplateNameForTheRoot() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let defined = try fixture.invoke(
      flags + [#"{{define ""}}root={{.Name}}{{end}}{{/* comment */}}"# + "\u{a0}"])
    #expect(defined.status == 0 && defined.output == "root=demo-web-1\n")
    let conflicting = try fixture.invoke(flags + [#"{{define ""}}{{.Name}}{{end}}other"#])
    #expect(
      conflicting.status != 0 && conflicting.output.isEmpty
        && conflicting.error.contains("multiple definitions"))
    let recursive = try fixture.invoke(flags + [#"{{template "" .}}"#])
    #expect(
      recursive.status != 0 && recursive.output.isEmpty
        && recursive.error.contains("execution depth"))
  }

  @Test func psFormatsMarshalJSONAsGoBytes() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", arguments: ["echo", "fixture"])
    let flags = ["-p", "demo", "ps", "--format"]

    let format = #"""
      {{- $bytes := .MarshalJSON -}}
      {{- $prefix := slice $bytes 0 2 -}}
      {{- printf "%T|%.12s|%.2q|%.2x|%#v|%v" $bytes $bytes $bytes $bytes $prefix $prefix -}}|
      {{- json $prefix -}}|{{- join $prefix "," -}}|{{- len $prefix -}}|
      {{- printf "%T" (index $prefix 0) -}}|
      {{- range $i, $b := $prefix -}}{{$i}}={{$b}};{{- end -}}|
      {{- eq $bytes nil -}}
      """#
    let result = try fixture.invoke(flags + [format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output
        == #"[]uint8|{"Command":"|"{\""|7b22|[]byte{0x7b, 0x22}|[123 34]|"eyI="|123,34|2|uint8|0=123;1=34;|false"#
        + "\n")

    let resliced = try fixture.invoke(
      flags + [
        #"{{$prefix := slice .MarshalJSON 0 1 3}}{{printf "%s|%X" (slice $prefix 0 3) (slice $prefix 0 3)}}"#
      ])
    #expect(resliced.status == 0 && resliced.output == #"{"C|7B2243"# + "\n")

    let row = try fixture.invoke(
      flags + [#"{{eq (printf "%s" .MarshalJSON) (json .)}}"#])
    #expect(row.status == 0 && row.output == "true\n")

    let effects = try fixture.invoke(
      flags + [#"{{$f := .FieldsUsed}}{{json $f}}|{{printf "%.2s" .MarshalJSON}}|{{json $f}}"#])
    #expect(effects.status == 0 && effects.output == #"null|{"|{"Size":{}}"# + "\n")

    let invalid = try fixture.invoke(flags + ["{{.MarshalJSON .Name}}"])
    #expect(
      invalid.status != 0 && invalid.output.isEmpty
        && invalid.error.contains("does not accept arguments"))
  }

  @Test func volumeAndStatsTemplatesCanMarshalRows() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.volume("demo_cache", labels: [:])
    let format = #"{{printf "%T" .MarshalJSON}}:{{eq (printf "%s" .MarshalJSON) (json .)}}"#
    for command in [["volumes"], ["stats", "--no-stream"]] {
      let result = try fixture.invoke(["-p", "demo"] + command + ["--format", format])
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(result.output == "[]uint8:true\n")
    }
  }

  @Test func psFormatsTypedNilMapPointers() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let result = try fixture.invoke([
      "-p", "demo", "ps", "--format",
      #"{{printf "%p|%#p|%012p|%.6p|%#v|%p" .FieldsUsed .FieldsUsed .FieldsUsed .FieldsUsed .FieldsUsed nil}}"#,
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output == "0x0|0|0x000000000000|0x000000|map[string]interface {}(nil)|%!p(<nil>)\n")
  }

  @Test func psDistinguishesTypedNilAndFormatsCompositeValues() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web",
      ports: [["hostAddress": "127.0.0.1", "hostPort": 8080, "containerPort": 80]])
    let flags = ["-p", "demo", "ps", "--format"]
    let values = try fixture.invoke(
      flags + [
        #"{{eq .FieldsUsed nil}}|{{printf "%#v" .FieldsUsed}}|{{.Size}}|{{eq .FieldsUsed nil}}|{{eq . .}}|{{eq (index .FieldsUsed "Size") .FieldsUsed.Size}}|{{join .FieldsUsed "/"}}"#
      ])
    #expect(
      values.status == 0
        && values.output == "true|map[string]interface {}(nil)|0B|false|true|true|{}\n")
    let composite = try fixture.invoke(
      flags + [
        #"{{printf "%04v" (split "A-B" "-")}}|{{printf "%.1v" (split .Name "-")}}|{{printf "%#v" .Publishers}}|{{printf "%.1v" (index .Publishers 0)}}|{{printf "%#+v" "\u00e9"}}"#
      ])
    #expect(
      composite.status == 0
        && composite.output
          == #"[000A 000B]|[d w 1]|api.PortPublishers{api.PortPublisher{URL:"127.0.0.1", TargetPort:80, PublishedPort:8080, Protocol:"tcp"}}|8|"é""#
          + "\n"
    )
    let nilHeader = try fixture.invoke(
      flags + [#"{{$header := .Header}}{{$header.Missing}}|{{(.FullHeader).Missing}}"#])
    #expect(nilHeader.status == 0 && nilHeader.output == "<no value>|<no value>\n")
    for (format, diagnostic) in [
      ("{{.FullHeader.Missing}}", "nil pointer evaluating"),
      (#"{{join . "/"}}"#, "join expects a slice or map"),
      (#"{{pad "x" (index .Name 0) 0}}"#, "expects an int, got uint8"),
    ] {
      let rejected = try fixture.invoke(flags + [format])
      #expect(
        rejected.status != 0 && rejected.output.isEmpty && rejected.error.contains(diagnostic))
    }
    let byteIndex = try fixture.invoke(flags + [#"{{index .Name (index "\x01" 0)}}"#])
    #expect(byteIndex.status == 0 && byteIndex.output == "101\n")
  }

  @Test func psPreservesTemplateStringBytesThroughFunctionsAndOutput() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-template-bytes-1", service: "template-bytes")
    let flags = ["-p", "demo", "ps", "--format"]
    let bytes = try fixture.invoke(
      flags + [
        #"{{printf "%x:%d:%q" (slice "\u00e9" 0 1) (len "\xf0\x9f") (truncate "\u00e9" 1)}}|{{printf "%.1s" "\xf0\x9f"}}|{{join (split "\xe2-\x82\xac" "-") ""}}|{{urlquery "\xff"}}|{{index "\xff" 0}}"#
      ])
    try #require(bytes.status == 0, Comment(rawValue: bytes.error))
    #expect(
      bytes.outputBytes
        == Data("c3:2:\"\\xc3\"|".utf8) + Data([0xf0]) + Data("|\u{20ac}|%FF|255\n".utf8))

    let table = try fixture.invoke(flags + [#"table {{printf "%s" "\xff"}}\t{{.Service}}"#])
    try #require(table.status == 0, Comment(rawValue: table.error))
    var expectedTable = Data([0xff])
    expectedTable.append(contentsOf: "\tSERVICE\n".utf8)
    expectedTable.append(0xff)
    expectedTable.append(contentsOf: "   template-bytes\n".utf8)
    #expect(table.outputBytes == expectedTable)

    let casing = try fixture.invoke(
      flags + [
        #"{{upper "\u00df\u1f80"}} {{lower "\u0130"}} {{title "\u00df \u01f3"}}"#
      ])
    #expect(casing.status == 0 && casing.output == "\u{df}\u{1f88} i \u{df} \u{1f2}\n")
  }

  @Test func psFormatsTemplateByteRangesAndUnicodeWordBoundaries() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let format = #"""
      {{- range $i := index "\x02" 0 -}}
        {{- printf "%T:%#v/%T:%v;" $i $i . . -}}
      {{- end -}}|{{title "a\u200bb a\u0085b a\u2028b a_b"}}
      """#
    let result = try fixture.invoke(flags + [format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output == "uint8:0x0/uint8:0;uint8:0x1/uint8:1;|A\u{200b}b A\u{85}B A\u{2028}B A_b\n")
  }

  @Test func psFormatsTemplateNumericFlagsAndPrecision() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let numeric = try fixture.invoke(
      flags + [
        #"{{printf "%.0x|%#.1X|%+015.2x|%#g|%#x" 1.5 15.99 15.99 1e-323 1e-323}}"#
      ])
    #expect(numeric.status == 0, Comment(rawValue: numeric.error))
    #expect(numeric.output == "0x1p+01|0X1.0P+04|+00000x1.00p+04|1.00000e-323|0x1.0000p-1073\n")
    let flagsAndTypes = try fixture.invoke(
      flags + [
        #"{{printf "% v|% v|%#08.3v|%#08.3v|%10.3T|%#012U|%#.3O|%+ #8.3q" 31 1.5 31 (index "A" 0) 1.5 'A' 65 1.5}}"#
      ])
    #expect(flagsAndTypes.status == 0, Comment(rawValue: flagsAndTypes.error))
    #expect(
      flagsAndTypes.output
        == " 31| 1.5|     031|   0x041|       flo|  U+0041 'A'|0o0101|%!q(float64=   +1.50)\n")
    let composite = try fixture.invoke(flags + [#"{{printf "%P" (split "foo-bar" "-")}}"#])
    #expect(composite.status == 0 && composite.output == "[%!P(string=foo) %!P(string=bar)]\n")
  }

  @Test func psDistinguishesTemplateVariableNamesByBytes() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let format = """
      {{- $K := "ascii" -}}
      {{- with $\u{212a} := "kelvin" -}}
        {{- $K -}}/{{- $\u{212a} -}}/
        {{- $\u{212a} = $.Service -}}{{- $\u{212a} -}}
      {{- end -}}|{{- $K -}}
      """
    let result = try fixture.invoke(flags + [format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "ascii/kelvin/web|ascii\n")
  }

  @Test func psKeepsTemplateFieldUsageVisibleThroughBindings() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-worker-1", service: "worker")
    let flags = ["-p", "demo", "ps", "--format"]
    let format = #"""
      {{- define "size"}}{{.Size}}{{end -}}
      {{- $fields := .FieldsUsed -}}
      {{- json $fields -}}|
      {{- if eq .Service "web" -}}
        {{- template "size" . -}}|
        {{- range $key, $value := $fields -}}
          {{- $key}}={{json $value -}}
        {{- end -}}
      {{- end -}}|
      {{- json $fields -}}
      """#
    let result = try fixture.invoke(flags + [format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "null|0B|Size={}|{\"Size\":{}}\nnull||null\n")

    let evaluated = try fixture.invoke(
      flags + [
        #"{{$fields := .FieldsUsed}}{{printf "%#v|%s" $fields .Size}}"#,
        "web",
      ])
    #expect(
      evaluated.status == 0
        && evaluated.output == "map[string]interface {}{\"Size\":struct {}{}}|0B\n")
  }

  @Test func psFormatsTemplateJSONNumbersWithGoExponents() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let format = #"""
      {{- json -0.0 -}}|{{- 1e-6 | json -}}|{{- json -1.01e-6 -}}|{{- json 9.99999e-7 -}}|
      {{- json 9.123456789012345e20 -}}|{{- json 1e21 -}}|{{- json 4.9406564584124654e-324 -}}
      """#
    let result = try fixture.invoke(["-p", "demo", "ps", "--format", format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output == "-0|0.000001|-0.00000101|9.99999e-7|912345678901234500000|1e+21|5e-324\n")
  }

  @Test func psLooksUpTemplateLabelsByBytes() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web",
      labels: ["fixture.n-\u{e4}_Me": "query value", "fixture.\u{fffd}": "replacement"])
    let flags = ["-p", "demo", "ps", "--format"]
    let format =
      #"{{"fixture.n-\u00e4_Me" | .Label | urlquery}}|{{.Label "fixture.n-a\u0308_Me"}}|{{.Label "fixture.\xff"}}|{{.Label "fixture.\ufffd"}}"#
    let result = try fixture.invoke(flags + [format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "query+value|||replacement\n")

    let table = try fixture.invoke(
      flags + [#"table {{printf "%x" (.Label "fixture.\xff_")}}\t{{.Service}}"#])
    #expect(table.status == 0 && table.output == "ff20      SERVICE\n          web\n")
  }

  @Test func psMatchesGoPrintfArgumentIndexesAndComplexValues() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-template-numbers-1", service: "template-numbers")
    let flags = ["-p", "demo", "ps", "--format"]
    let indexes = try fixture.invoke(
      flags + [
        #"{{printf "%[0]s|%[99]s|%[a]s|%s" "one"}};{{printf "%[2]3d|%[2].3d|%[1]*.[3]*[2]f|%[0]%" 8 1.25 2}}"#
      ])
    try #require(indexes.status == 0, Comment(rawValue: indexes.error))
    #expect(
      indexes.output
        == "%!s(BADINDEX)|%!s(BADINDEX)|%!s(BADINDEX)|one;%!d(BADINDEX)|%!d(BADINDEX)|    1.25|%\n")

    let complex = try fixture.invoke(
      flags + [
        #"{{printf "%T %v %+v %#v %.1f" 1+2i -1e-2+0x1p+2i 3i 0i 1-2i}}|{{eq 1+2i 1e0+2.0i}}|{{if 0i}}yes{{else}}zero{{end}}|{{-2i}}"#
      ])
    try #require(complex.status == 0, Comment(rawValue: complex.error))
    #expect(
      complex.output
        == "complex128 (-0.01+4i) (0+3i) (0+0i) (1.0-2.0i)|true|zero|(0-2i)\n")

    let diagnostics = try fixture.invoke(
      flags + [
        #"{{printf "%010x|%10p|%.3f" 1+2i "x" "three"}}"#
      ])
    #expect(
      diagnostics.status == 0
        && diagnostics.output
          == "(0000x1p+00+000x1p+01i)|%!p(string=         x)|%!f(string=thr)\n"
    )
  }

  @Test func formatsTableHeadingsAndOutputWithDockerFunctions() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "ps", "--format"]
    let format =
      #"table {{slice .Name 5 10}}\t{{index (split .Image ":") 1}}\t{{truncate (.Service | lower) 2}}"#
    let result = try fixture.invoke(flags + [format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "\nweb-1     3         we\n")

    let validHeader = try fixture.invoke(
      flags + [
        #"table {{slice .Name 0 2}}\t{{index (split .Image ":") 1}}\t{{truncate (.Service | lower) 2}}"#
      ])
    try #require(validHeader.status == 0, Comment(rawValue: validHeader.error))
    #expect(validHeader.output == "NA        77        SERVICE\nde        3         we\n")

    let sections = try fixture.invoke(
      flags + [#"table {{.Name}}\t{{.Image}}\n---\nLONG-COLUMN\t{{.Service}}"#])
    #expect(
      sections.status == 0
        && sections.output
          == "NAME      IMAGE\n---\nLONG-COLUMN   SERVICE\ndemo-web-1    alpine:3\n---\nLONG-COLUMN   web\n"
    )

    let rowsWithoutHeadings = try fixture.invoke(
      flags + [#"table {{range .Publishers}}{{.URL}}{{else}}{{.Name}}{{end}}"#])
    #expect(rowsWithoutHeadings.status == 0 && rowsWithoutHeadings.output == "\ndemo-web-1\n")

  }

  @Test func psTablePadsByDisplayWidth() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-w5-1", service: "w5")
    let format =
      #"table {{.Name}}\t{{.Service}}\nLONG-WIDE-{{print "\u65e5"}}\tC\nA-{{print "\U0001f469\U0001f3fd\u200d\U0001f4bb-\U0001f1ef\U0001f1f5-\uff3a"}}\tD\ne{{print "\u0301"}}\tE"#
    let result = try fixture.invoke(["-p", "demo", "ps", "--format", format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let wide = "LONG-WIDE-\u{65e5}   C\n"
    let emoji =
      "A-\u{1f469}\u{1f3fd}\u{200d}\u{1f4bb}-\u{1f1ef}\u{1f1f5}-\u{ff3a}     D\n"
    let combining = "e\u{0301}              E\n"
    #expect(
      result.outputBytes
        == Data(
          ("NAME           SERVICE\n" + wide + emoji + combining
            + "demo-w5-1      w5\n" + wide + emoji + combining).utf8))
  }

  @Test func psFormatsSignedHexadecimalTemplateConstants() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-format-hex-1", service: "format-hex")
    let format =
      #"{{printf "%T:%v %T:%v %T:%v %T:%v %T:%v %T:%v" +0x1e +0x1e -0X_1E -0X_1E 0x1e 0x1e -0x1f -0x1f 0x1.ep2 0x1.ep2 -0x8000000000000000 -0x8000000000000000}}"#
    let result = try fixture.invoke(["-p", "demo", "ps", "--format", format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output
        == "float64:30 float64:-30 int:30 int:-31 float64:7.5 int:-9223372036854775808\n")

    let typed = try fixture.invoke(
      ["-p", "demo", "ps", "--format", #"{{pad "x" +0x0e 0}}|{{truncate "abc" 2e0}}"#])
    #expect(typed.status == 0 && typed.output == "              x|ab\n")
  }

  @Test func psDefersUnsignedTemplateIntegerOverflowUntilEvaluation() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-format-overflow-1", service: "format-overflow")
    let flags = ["-p", "demo", "ps", "--format"]
    let skipped = try fixture.invoke(
      flags + [
        #"{{if false}}{{18446744073709551615}}{{printf "%T" 0xffff_ffff_ffff_ffff}}{{else}}reachable{{end}}|{{or true 9223372036854775808}}|{{and false 0x800000000000000e}}"#
      ])
    #expect(skipped.status == 0 && skipped.output == "reachable|true|false\n")

    let evaluated = try fixture.invoke(flags + ["before{{18446744073709551615}}after"])
    #expect(
      evaluated.status != 0 && evaluated.output.isEmpty
        && evaluated.error.contains("18446744073709551615 overflows int"))

    for word in ["18446744073709551616", "+9223372036854775808", "-9223372036854775809"] {
      let invalid = try fixture.invoke(flags + ["{{if false}}{{\(word)}}{{end}}"])
      #expect(
        invalid.status != 0 && invalid.output.isEmpty && invalid.error.contains("integer overflow"))
    }
    for word in ["0x10000000000000000", "0_x1e", "1__0", "1_.0"] {
      let invalid = try fixture.invoke(flags + ["{{if false}}{{\(word)}}{{end}}"])
      #expect(
        invalid.status != 0 && invalid.output.isEmpty
          && invalid.error.contains("illegal number syntax"))
    }
  }

  @Test func reportsTemplateParseAndExecutionErrorsWithoutPartialOutput() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let flags = ["-p", "demo", "ps", "--format"]
    for (format, diagnostic) in [
      ("{{mystery .Name}}", "is not defined"),
      ("{{if .Name}}", "missing {{end}}"),
      ("{{ | .Name}}", #"unexpected "|" in command"#),
      ("{{.Name || upper}}", #"unexpected "|" in command"#),
      ("{{if false}}{{.Name | .}}{{end}}", "non-executable command"),
      (#"{{if false}}{{print "a""b"}}{{end}}"#, "delimiter between operands"),
      ("{{if false}}{{print(.Name)}}{{end}}", "delimiter between operands"),
      (#"{{if false}}{{print "\x+1"}}{{end}}"#, "invalid numeric escape"),
      (#"{{if false}}{{print "\u+123"}}{{end}}"#, "invalid numeric escape"),
      ("{{if false}}{{.e\u{0301}}}{{end}}", "invalid field path"),
      ("{{if false}}{{.x\u{00b2}}}{{end}}", "invalid field path"),
      ("{{$absent}}", "undefined variable"),
      ("{{break}}", "outside a range"),
    ] {
      let result = try fixture.invoke(flags + [format])
      #expect(result.status != 0 && result.output.isEmpty && result.error.contains(diagnostic))
    }
    try fixture.record(
      "demo-app-1", service: "app",
      ports: [["hostPort": 8080, "containerPort": 80]])
    try fixture.record("demo-web-1", service: "web")
    for (format, diagnostic) in [
      (#"{{printf "%s " .Name}}{{(index .Publishers 0).URL}}"#, "index out of range"),
      ("{{upper .Name .State}}", "expects 1 arguments"),
      ("{{pad .Name -1 0}}", "pad counts"),
      ("{{range 100001}}{{end}}", "execution limit"),
      ("{{$unassigned = .Name}}", "undefined variable"),
      (#"{{index (index (split .Name "-") 0) 99}}"#, "index out of range"),
      (#"{{slice (slice (split .Name "-") 0 1 1) 0 2}}"#, "slice index out of range"),
      (#"{{split (printf "%100000sX" "") ""}}"#, "split exceeds 100000 elements"),
      (#"{{printf "%.*x" 100001 1.5}}"#, "printf precision exceeds 100000"),
      (
        #"{{range 500}}{{if printf "%100000s" ""}}{{end}}{{end}}"#,
        "template exceeded data limit"
      ),
      (#"{{define "loop"}}{{template "loop" .}}{{end}}{{template "loop" .}}"#, "execution depth"),
    ] {
      let result = try fixture.invoke(flags + [format])
      #expect(result.status != 0 && result.output.isEmpty && result.error.contains(diagnostic))
    }
  }

  @Test func formatsDockerVolumeFieldsAndLabelMethods() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.volume(
      "demo_cache",
      labels: [
        "role": "cache", "role.detail": "primary", "com.example.workspace_name": "local cache",
      ])
    let flags = ["-p", "demo", "volumes", "--format"]
    let format =
      #"{{- with .Label "role" -}}{{$.Name}}:{{. | upper}}{{- end}} {{.Mountpoint}} {{.Size}}"#
    let result = try fixture.invoke(flags + [format])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "demo_cache:CACHE /volumes/demo_cache N/A\n")
    let builtins = try fixture.invoke(
      flags + [
        #"{{block "volume" $v := .}}{{.Name}}{{end}}:{{urlquery ($v.Label "role")}}:{{len .Scope}}"#
      ])
    #expect(builtins.status == 0 && builtins.output == "demo_cache:cache:5\n")
    let root = try fixture.invoke(
      flags + [#"{{define ""}}{{printf "%.1v" (split (.Label "role") "a")}}{{end}}"#])
    #expect(root.status == 0 && root.output == "[c c]\n")
    let table = try fixture.invoke(
      flags + [#"table {{.Name}}\t{{.Label "com.example.workspace_name"}}"#])
    #expect(
      table.status == 0
        && table.output == "VOLUME NAME   workspace name\ndemo_cache    local cache\n")
    let raw = try fixture.invoke(flags + ["raw"])
    #expect(raw.status == 0 && raw.output == "name: demo_cache\ndriver: local\n\n")
    let json = try fixture.invoke(flags + ["json"])
    try #require(json.status == 0, Comment(rawValue: json.error))
    #expect(
      try Value.parseJSON(json.output)["Labels"]
        == "com.docker.compose.project=demo,com.example.workspace_name=local cache,role.detail=primary,role=cache"
    )
  }

  @Test func psAndStatsUseDockerConfigFormats() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let directory = fixture.directory.appendingPathComponent("docker-config")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let config = directory.appendingPathComponent("config.json")
    let project = ["-p", "demo"]
    let stats = ["stats", "--no-stream"]
    let commands = [(["ps"], "NAME", "web\n"), (stats, "CONTAINER ID", "demo-web-1 5\n")]

    func output(_ arguments: [String], warning: String = "") throws -> String {
      let result = try fixture.invoke(arguments, dockerConfig: directory.path)
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(result.error == warning)
      return result.output
    }

    let preferences =
      #"{"psFormat":"{{.Service}}","statsFormat":"{{.Name}} {{.PIDs}}","fixture":{"note":"fixture-marker \" } {"}}"#
    let warningPrefix = "WARNING: Error parsing config file (config.json): "
    let malformed = warningPrefix + "expected a JSON object\n"
    let fallbackConfigs: [(String?, String)] = [
      (nil, ""), ("", ""), (" \t\r\n", ""), ("{}", ""),
      (#"{"psFormat":"","statsFormat":""}"#, ""),
      ("null" + preferences, ""), ("[]" + preferences, malformed),
      (String(preferences.dropLast()), malformed),
      (#"{"psFormat":"json",}"#, malformed),
      (#"{"psFormat":"json","other":[1,]}"#, malformed),
      (#"{"psFormat":"json",,"other":true}"#, malformed),
    ]
    for (contents, warning) in fallbackConfigs {
      if let contents { try Data(contents.utf8).write(to: config) }
      for (command, header, _) in commands {
        let table = try output(project + command, warning: warning)
        #expect(table.hasPrefix(header) && table.contains("demo-web-1"))
      }
    }

    try Data(#"{"psFormat":"{{.Service}}","statsFormat":{"fixture":"fixture-marker"}}"#.utf8)
      .write(to: config)
    let mistyped = warningPrefix + "expected a string for statsFormat\n"
    #expect(try output(project + ["ps"], warning: mistyped) == "web\n")
    let statsTable = try output(project + stats, warning: mistyped)
    #expect(statsTable.hasPrefix("CONTAINER ID") && statsTable.contains("demo-web-1"))

    try Data((preferences + "\n{}").utf8).write(to: config)
    for (command, _, expected) in commands {
      #expect(try output(project + command) == expected)
    }

    let wrongFormat = warningPrefix + "expected a string for psFormat\n"
    for (members, warning) in [
      (#""PsFormat":"first","psFormat":"last""#, ""),
      (#""psFormat":"first","psFormat":"last""#, ""),
      (#""psFormat":"first","ps\u0046ormat":"last""#, ""),
      (#""psFormat":"last","PSFORMAT":null"#, ""),
      (#""psFormat":"last","PSFORMAT":{"unexpected":"fixture-marker"}"#, wrongFormat),
      (#""psFormat":42,"PSFORMAT":"last""#, wrongFormat),
    ] {
      try Data("{\(members)}".utf8).write(to: config)
      let actual = try output(project + ["ps"], warning: warning)
      #expect(actual == "last\n")
    }

    try Data(preferences.utf8).write(to: config)
    for (command, _, expected) in commands {
      let configured = try output(project + command)
      let empty = try output(project + command + ["--format="])
      #expect(configured == expected)
      #expect(empty == expected)
      let explicit = try output(project + command + ["--format", "explicit {{.Name}}"])
      #expect(explicit == "explicit demo-web-1\n")
    }
    #expect(try output(project + ["ps", "--quiet"]) == "demo-web-1\n")
    #expect(try output(project + ["ps", "--services"]) == "web\n")
    #expect(try output(project + stats + ["--aggregate"]).hasPrefix("PROJECT"))
    #expect(try output(stats + ["--all-projects"]).hasPrefix("PROJECT"))

    let home = fixture.directory.appendingPathComponent(".docker")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data(#"{"PSFORMAT":"json","sTATSfORMAT":"json","detachKeys":false}"#.utf8)
      .write(to: home.appendingPathComponent("config.json"))
    for (command, header, _) in commands {
      let result = try fixture.invoke(project + command)
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(try Value.parseJSON(result.output)["Name"] == "demo-web-1")
      #expect(result.error == warningPrefix + "expected a string for detachKeys\n")
      let table = try fixture.invoke(project + command + ["--format", "table"])
      #expect(table.status == 0 && table.output.hasPrefix(header) && table.error.isEmpty)
    }
  }

  @Test func statsAcceptsFieldTemplatesExceptForProjectSummaries() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let flags = ["-p", "demo", "stats", "--no-stream", "--format", "{{.Name}} {{.PIDs}}"]
    let stats = try fixture.invoke(flags)
    #expect(stats.status == 0 && stats.output == "demo-web-1 5\n")
    let functions = try fixture.invoke([
      "-p", "demo", "stats", "--no-stream", "--format",
      #"{{if .PIDs}}{{printf "%s=%s (%s)" .Container .PIDs (index (split .CPUPerc "%") 0)}}{{end}}"#,
    ])
    #expect(functions.status == 0 && functions.output == "demo-web-1=5 (25.00)\n")
    let template = try fixture.invoke(
      Array(flags.dropLast()) + [
        #"{{template "cpu" $cpu := split .CPUPerc "."}}{{define "cpu"}}{{index . 0}}{{end}}:{{index $cpu 1}}"#
      ])
    #expect(template.status == 0 && template.output == "25:00%\n")
    let composite = try fixture.invoke(
      Array(flags.dropLast()) + [#"{{printf "%04v" (split .CPUPerc ".")}}"#])
    #expect(composite.status == 0 && composite.output == "[0025 000%]\n")
    let project = try fixture.invoke(flags + ["--aggregate"])
    #expect(project.status != 0 && project.calls.isEmpty)
  }

  @Test func statsWithoutRowsSkipsTemplateEvaluation() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let arguments = ["-p", "demo", "stats", "--no-stream", "--format", "{{.Name"]
    let empty = try fixture.invoke(arguments)
    #expect(empty.status == 0 && empty.output.isEmpty && empty.error.isEmpty)
    try fixture.record("demo-web-1", service: "web")
    let populated = try fixture.invoke(arguments)
    #expect(populated.status != 0 && populated.output.isEmpty)
    #expect(populated.error.contains("unclosed action"))
  }

  @Test func inventoryTemplateFieldErrorsIdentifyTheFormatterContext() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.volume("demo_cache", labels: [:])
    let operations = [
      (["ps"], "Unknown", "*formatter.ContainerContext"),
      (["volumes"], "ID", "*formatter.volumeContext"),
      (["stats", "--no-stream"], "Image", "*container.statsContext"),
    ]
    for (command, field, type) in operations {
      let result = try fixture.invoke(["-p", "demo"] + command + ["--format", "{{.\(field)}}"])
      #expect(result.status != 0 && result.output.isEmpty)
      #expect(result.error.contains("can't evaluate field \(field) in type \(type)"))
    }
  }

  @Test func inventoryCommandsKeepTheirDockerFormatContracts() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let project = ["-p", "demo"]
    let emptyImages = try fixture.invoke(project + ["images", "--format", "json"])
    #expect(emptyImages.status == 0 && emptyImages.output == "null\n\n")
    let emptyProjects = try fixture.invoke(["ls", "--format", "json"])
    #expect(emptyProjects.status == 0 && emptyProjects.output == "[]\n")
    let emptyStats = try fixture.invoke(project + ["stats", "--no-stream", "--format", "table"])
    #expect(emptyStats.status == 0 && emptyStats.output.isEmpty)

    for command in ["images", "ls"] {
      let arguments = command == "ls" ? [command] : project + [command]
      let table = try fixture.invoke(arguments)
      let pretty = try fixture.invoke(arguments + ["--format", "pretty"])
      #expect(pretty.status == 0 && pretty.output == table.output)
      let unsupported = try fixture.invoke(arguments + ["--format", "{{json .}}"])
      #expect(unsupported.status != 0 && unsupported.output.isEmpty)
    }

    try fixture.record("demo-app-1", service: "app", configFiles: "/compose.yaml")
    let legacyProjects = try fixture.invoke(["ls", "--format", "{{json.}}"])
    #expect(legacyProjects.status == 0)
    #expect(try Value.parseJSON(legacyProjects.output)["Name"] == "demo")
    let images = try fixture.invoke(project + ["images", "--format", "JSON"])
    #expect(images.status == 0)
    let image = try Value.parseJSON(images.output)["demo-app-1"]
    #expect(
      image["Repository"] == "alpine" && image["Tag"] == "3" && image["Platform"] == .object([:]))

    try fixture.volume("demo_cache", labels: [:])
    let emptyVolumeFormat = try fixture.invoke(project + ["volumes", "--format", ""])
    #expect(emptyVolumeFormat.status == 0 && emptyVolumeFormat.output == "\n")
    let volumes = try fixture.invoke(
      project + [
        "volumes", "--format", #"{{printf "%T" .}}|{{json .Header}}|{{json .FullHeader}}"#,
      ])
    #expect(volumes.status == 0 && volumes.output == "*formatter.volumeContext|null|null\n")
    let unknown = try fixture.invoke(project + ["volumes", "--format", "{{.ID}}"])
    #expect(unknown.status != 0 && unknown.output.isEmpty)
  }

  @Test func statsShowsDockerUnitsAndZeroesForStoppedContainers() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-task-1", service: "task", state: "stopped", started: true)
    let format =
      #"{{printf "%T" .}}|{{json .Header}}|{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}|{{.NetIO}}|{{.BlockIO}}|{{.PIDs}}"#
    let result = try fixture.invoke(
      ["-p", "demo", "stats", "--all", "--no-stream", "--format", format])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(
      Set(result.output.split(separator: "\n").map(String.init)) == [
        "*container.statsContext|null|demo-task-1|0.00%|0B / 0B|0B / 0B|0B / 0B|0",
        "*container.statsContext|null|demo-web-1|25.00%|1.25KiB / 2MiB|1.5kB / 2kB|0B / 0B|5",
      ])
  }

  @Test func versionSelectsTheCommandFormatAndShortTakesPriority() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let pretty = try fixture.invoke(["version", "--format", "pretty"])
    let json = try fixture.invoke(["-f", "missing.yaml", "version", "-f", "json"])
    let short = try fixture.invoke(["version", "--short", "--format=json"])
    try #require(pretty.status == 0 && json.status == 0 && short.status == 0)
    #expect(pretty.output == "Apple Container Compose version \(Compose.version)\n")
    #expect(try Value.parseJSON(json.output)["version"].string == Compose.version)
    #expect(short.output == "\(Compose.version)\n")
    let shortcut = try fixture.invoke(["-v", "-f", "json"])
    #expect(shortcut.status == 0 && shortcut.output == json.output)
    let shortShortcut = try fixture.invoke(["--version", "--short=t"])
    #expect(shortShortcut.status == 0 && shortShortcut.output == short.output)
    let configHelp = try fixture.invoke(["--version", "config", "--help"])
    #expect(
      configHelp.status == 0 && configHelp.output.contains("Usage:  container compose config"))
  }

  @Test func cliScopesHelpAndAppliesDeprecatedRootOptions() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let directory = fixture.directory.appendingPathComponent("legacy", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    try Data("services: {legacy: {image: alpine:3.23}}".utf8).write(
      to: directory.appendingPathComponent("compose.yaml"))
    let root = try fixture.invoke(["--help"])
    #expect(root.status == 0 && root.output.contains("Usage:  container compose [OPTIONS] COMMAND"))
    #expect(root.output.contains("--project-directory"))
    #expect(!root.output.contains("--workdir"))
    let help = try fixture.invoke(["--help", "config"])
    #expect(help.status == 0 && help.output.contains("--dry-run"))
    #expect(!help.output.contains("--project-directory"))
    let legacy = try fixture.invoke(["--workdir=legacy", "config", "--services"])
    #expect(legacy.status == 0 && legacy.output == "legacy\n")
    #expect(legacy.error.contains("--workdir is deprecated"))
    let conflicting = try fixture.invoke([
      "--workdir=legacy", "--project-directory=.", "config", "--services",
    ])
    #expect(conflicting.status == 1 && conflicting.error.contains("cannot be combined"))
    let ansiConflict = try fixture.invoke(["--no-ansi", "--ansi=always", "config", "--services"])
    #expect(ansiConflict.status == 1 && ansiConflict.error.contains("cannot specify DEPRECATED"))
    let misplaced = try fixture.invoke(["config", "--file=legacy/compose.yaml", "--services"])
    #expect(misplaced.status == 1 && misplaced.error == "unknown flag: --file\n")
    #expect(misplaced.calls.isEmpty)
  }

  @Test func cliEndOfOptionsOnlyAllowsLeafArguments() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    for (flags, command) in [
      (["--", "config"], "config"),
      (["bridge", "--", "convert"], "bridge convert"),
      (["bridge", "transformations", "--", "ls"], "bridge transformations ls"),
    ] {
      let result = try fixture.invoke(flags)
      #expect(result.status == 1 && result.output.contains("Commands:"))
      #expect(result.error.contains("unknown container command"))
      #expect(result.error.contains(command))
    }
    let rootHelp = try fixture.invoke(["--help", "missing"])
    #expect(rootHelp.status == 0 && rootHelp.output.contains("Commands:"))
    try fixture.record("demo-web-1", service: "web")
    let guest = try fixture.invoke([
      "-p", "demo", "exec", "-it", "--interactive=f", "--index=0", "--", "web", "printf", "--",
      "--help", "-t",
    ])
    #expect(guest.status == 42)
    #expect(guest.calls == [["exec", "demo-web-1", "printf", "--", "--help", "-t"]])
  }

  @Test func cliValidatesEachTypedOptionBeforeHelpAndDecodesIntegerBases() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-web-2", service: "web", index: 2)
    for value in ["0x_2", "+0B10", "0o2", "02"] {
      let result = try fixture.invoke(["-p", "demo", "exec", "--index", value, "web", "true"])
      #expect(
        result.status == 42 && result.calls == [["exec", "--interactive", "demo-web-2", "true"]])
    }
    for (flags, error) in [
      (["--parallel", "08", "--parallel", "2", "config", "--help"], "invalid --parallel"),
      (["logs", "--index", "0x2_", "--help"], "invalid --index"),
      (["up", "--wait=TrUe", "--help"], "expected a boolean for --wait"),
    ] {
      let result = try fixture.invoke(flags)
      #expect(result.status == 1 && result.output.isEmpty && result.error.contains(error))
    }
  }

  @Test func commandUsageMatchesArgumentErrorsAndNestedAliases() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    for (arguments, usage) in [
      (["wait"], "wait SERVICE [SERVICE...] [OPTIONS]"),
      (["bridge", "transformations", "create"], "bridge transformations create [OPTION] PATH"),
      (
        ["cp"],
        "cp [OPTIONS] SERVICE:SRC_PATH DEST_PATH|-\n\tcontainer compose cp [OPTIONS] SRC_PATH|- SERVICE:DEST_PATH"
      ),
    ] {
      let expected = "Usage:  container compose " + usage + "\n\n"
      let help = try fixture.invoke(arguments + ["--help"])
      #expect(help.status == 0 && help.output.hasPrefix(expected))
      let missing = try fixture.invoke(arguments)
      #expect(missing.status != 0 && missing.error.contains(expected) && missing.calls.isEmpty)
    }
    let stats = try fixture.invoke(["stats", "--help"])
    #expect(stats.output.hasPrefix("Usage:  container compose stats [OPTIONS] [SERVICE]\n"))
    let list = try fixture.invoke(["bridge", "transformations", "list", "--help"])
    let alias = try fixture.invoke(["bridge", "transformations", "ls", "--help"])
    #expect(list.status == 0 && alias.status == 0 && list.output == alias.output)
    #expect(alias.output.contains("container compose bridge transformations ls"))
  }

  @Test func cliReportsArgumentAndOptionErrorsBeforeProjectLoading() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    for (flags, error) in [
      (["cp", "web:/file"], "'container compose cp' requires 2 arguments"),
      (["cp", "", "path"], "source can not be empty"),
      (["port", "web", "65536"], "invalid private port"),
      (["stats", "web", "worker"], "accepts at most 1 arg(s)"),
      (
        ["bridge", "transformations", "ls", "extra"],
        #"unknown command "extra""#
      ),
      (["logs", "--index=2"], "--index requires one service"),
      (["up", "-dw"], "--detach cannot be combined"),
      (["up", "--wait", "--watch"], "--wait cannot be combined"),
      (["up", "--no-build", "--watch"], "--no-build and --watch are incompatible"),
      (["up", "--detach", "--exit-code-from=web"], "--detach cannot be combined"),
      (["create", "--build", "--no-build"], "--build and --no-build are incompatible"),
      (["run", "--tty=false", "-T=false", "web"], "--tty and --no-tty can't be used together"),
      (["run", "-Pp8080:80", "web"], "--service-ports and --publish are incompatible"),
      (["ps", "--filter", "status"], "arguments to --filter should be in form KEY=VAL"),
      (["ps", "--filter", "source=build"], "not implemented"),
    ] {
      let result = try fixture.invoke(flags)
      #expect(result.status != 0 && result.output.isEmpty && result.calls.isEmpty)
      #expect(result.error.contains(error), Comment(rawValue: result.error))
    }
    let emptyExitService = try fixture.invoke(["up", "--detach", "--exit-code-from="])
    #expect(
      emptyExitService.status != 0 && emptyExitService.error.contains("no configuration file"))
  }

  @Test func psUsesTheLastFilterAndCombinesItWithRepeatedStatus() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-worker-1", service: "worker", state: "stopped", started: true)
    try fixture.record("demo-task-1", service: "task", state: "created")
    let result = try fixture.invoke([
      "-p", "demo", "ps", "-q", "--filter", "source=ignored", "--filter", "status=exited",
      "--status", "running", "--status", "missing",
    ])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "demo-web-1\ndemo-worker-1\n")
    let cleared = try fixture.invoke([
      "-p", "demo", "ps", "-q", "--filter=status=exited", "--filter=",
    ])
    #expect(cleared.status == 0 && cleared.output == "demo-web-1\n")
  }

  @Test func eventsReplayOnlyKnownTimesForSelectedServicesInOrder() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    try fixture.record("demo-web-run", service: "web", started: true, oneOff: true)
    try fixture.record("other-web-1", project: "other", service: "web", started: true)
    try fixture.record("demo-db-1", service: "db", started: true)
    let flags = ["-p", "demo", "events", "--json", "web"]
    let result = try fixture.invoke(
      flags + ["--since", "2025-12-31T23:59:00Z", "--until", "1767225601"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let events = try result.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(events.map { $0["action"] } == ["create", "start"])
    #expect(events.map { $0["time"] } == ["2025-12-31T23:59:59Z", "2026-01-01T00:00:00Z"])
    #expect(events.allSatisfy { $0["id"] == "demo-web-1" && $0["service"] == "web" })
    #expect(events.first?["attributes"] == ["name": "demo-web-1", "image": "alpine:3"])
    let filtered = try fixture.invoke(
      flags + ["--since=1767225599.5", "--until=2026-01-01T09:00:00.500+09:00"])
    try #require(filtered.status == 0, Comment(rawValue: filtered.error))
    #expect(try Value.parseJSON(filtered.output)["action"] == "start")
    let past = try fixture.invoke(flags + ["--until=5s"])
    #expect(past.status == 0 && past.output.isEmpty)
    for invalid in [
      ["--since=tomorrow"], ["--until=nan"],
    ] {
      let failed = try fixture.invoke(flags + invalid)
      #expect(failed.status != 0 && failed.output.isEmpty && !failed.error.isEmpty)
    }
  }

  @Test func eventsReplayHookRunnersAndProjectLabeledContainers() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "cc-init-demo", service: "web", started: true, oneOff: true, labels: [Label.hook: "pre_start"]
    )
    try fixture.record("demo-web-legacy", service: "web", started: true, owned: false)
    try fixture.record("demo-untagged-service", service: nil, started: true, owned: false)
    try fixture.record(
      "demo-manual", service: "web", started: true, labels: [Label.oneOff: "true"])
    try fixture.record("demo-web-run", service: "web", started: true, oneOff: true)
    try fixture.record("other-web-1", project: "other", service: "web", started: true)

    let flags = ["-p", "demo", "events", "--json", "--since=1767225590", "--until=1767225601"]
    let all = try fixture.invoke(flags)
    try #require(all.status == 0, Comment(rawValue: all.error))
    let events = try all.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    let byID = Dictionary(grouping: events) { $0["id"].string ?? "" }
    #expect(
      Set(byID.keys) == ["cc-init-demo", "demo-web-legacy", "demo-untagged-service", "demo-manual"])
    #expect(byID.values.allSatisfy { $0.map { $0["action"] } == ["create", "start"] })
    #expect(byID["demo-untagged-service"]?.allSatisfy { $0["service"] == "" } == true)

    let selected = try fixture.invoke(flags + ["web"])
    try #require(selected.status == 0, Comment(rawValue: selected.error))
    let matched = try selected.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(matched == events.filter { $0["service"] == "web" })
  }

  @Test func eventsUseDockerTimestampGrammarAndExactReplayBounds() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    try fixture.record(
      "demo-web-2", service: "web", index: 2, started: true,
      startedAt: "2026-01-01T00:00:00.000000005Z")
    let flags = ["-p", "demo", "events", "--json", "web"]
    for (since, until, expected) in [
      ("+1767225600", "1767225600", ["demo-web-1"]),
      ("2026-01-01T9:00+09:00", "2026-01-01T00:00:00Z", ["demo-web-1"]),
      ("2026-01-01T00:00:00,000000004Z", "1767225600.0000000060", ["demo-web-2"]),
      ("2026-01-01T00:00:00.000000001Z", "1767225601", ["demo-web-2"]),
      ("", "1767225601", []),
      ("100", "50", []),
    ] {
      let result = try fixture.invoke(flags + ["--since=\(since)", "--until=\(until)"])
      try #require(result.status == 0, Comment(rawValue: result.error))
      let rows = try result.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
      #expect(rows.compactMap { $0["id"].string } == expected)
      if expected == ["demo-web-2"] {
        #expect(rows.first?["time"] == "2026-01-01T00:00:00.000000005Z")
      }
    }
  }

  @Test func eventsResolveZoneFreeBoundsAtTheCurrentClientOffset() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let winter = zone.secondsFromGMT() == -8 * 3600
    let day = winter ? "2025-07-01" : "2026-01-01"
    let instant = winter ? "\(day)T08:00:00Z" : "\(day)T07:00:00Z"
    let shown = winter ? "\(day)T01:00:00-07:00" : "2025-12-31T23:00:00-08:00"
    try fixture.record("demo-web-1", service: "web", started: true, startedAt: instant)
    let result = try fixture.invoke(
      ["-p", "demo", "events", "--json", "--since=\(day)", "--until=\(instant)", "web"],
      timeZone: zone.identifier)
    try #require(result.status == 0, Comment(rawValue: result.error))
    let event = try Value.parseJSON(result.output)
    #expect(event["action"] == "start")
    #expect(event["time"] == .string(shown))
  }

  @Test func eventsLimitReplayBeforeFilteringByServiceOrUpperBound() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", started: true)
    for index in 1...129 {
      try fixture.record(
        "demo-db-\(index)", service: "db", index: index, started: true,
        createdAt: "2026-01-01T00:00:01Z", startedAt: "2026-01-01T00:00:02Z")
    }
    let flags = ["-p", "demo", "events", "--json", "--since=1767225590"]
    let replay = try fixture.invoke(flags + ["--until=1767225610"])
    try #require(replay.status == 0, Comment(rawValue: replay.error))
    let rows = try replay.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(rows.count == 256)
    #expect(rows.allSatisfy { $0["service"] == "db" })
    #expect(rows.filter { $0["action"] == "start" }.count == 129)
    let selected = try fixture.invoke(flags + ["--until=1767225610", "web"])
    #expect(selected.status == 0 && selected.output.isEmpty)
    let earlier = try fixture.invoke(flags + ["--until=1767225600"])
    #expect(earlier.status == 0 && earlier.output.isEmpty)
  }

  @Test func unsupportedRuntimeFlagsCanBeExplicitlyDisabled() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let project = ["-p", "demo"]
    let logs = try fixture.invoke(project + ["logs", "-t=false", "--no-log-prefix", "web"])
    #expect(logs.status == 0 && logs.output == "output for demo-web-1\n")
    let exec = try fixture.invoke(project + ["exec", "--privileged=false", "web", "true"])
    #expect(exec.status == 42)
    let commit = try fixture.invoke(
      project + ["--dry-run", "commit", "-p=false", "web", "demo/test"])
    #expect(commit.status == 0 && commit.error.contains("demo-web-1 Committed"))
    for command in [
      ["logs", "--timestamps"], ["logs", "--since", "10m"], ["logs", "--until", "1m"],
      ["exec", "--privileged", "web", "true"],
    ] {
      let failed = try fixture.invoke(project + command)
      #expect(failed.status != 0 && failed.calls.isEmpty)
      #expect(failed.error.contains("Apple container"))
    }
  }

  @Test func projectStatisticsAggregateOnlySelectedContainers() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-web-2", service: "web", index: 2)
    try fixture.record("other-app-1", project: "other", service: "app")
    let flags = ["stats", "--no-stream", "--format", "json"]
    let selected = try fixture.invoke(["-p", "demo"] + flags + ["--aggregate"])
    try #require(selected.status == 0, Comment(rawValue: selected.error))
    let summary = try Value.parseJSON(selected.output)
    #expect(summary["Project"] == "demo")
    #expect(summary["Containers"] == 2)
    #expect(summary["CPUPerc"] == "75.00%")
    #expect(summary["PIDs"] == 12)
    #expect(summary["MemUsage"] == "1.836KiB")
    let all = try fixture.invoke(flags + ["--all-projects"])
    try #require(all.status == 0, Comment(rawValue: all.error))
    let rows = try all.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(rows.map { $0["Project"] } == ["demo", "demo", "other"])
    #expect(rows.map { $0["PIDs"] } == [5, 7, 2])
    for invalid in [
      ["-p", "demo"] + flags + ["--all-projects"], flags + ["--all-projects", "app"],
    ] {
      #expect(try fixture.invoke(invalid).status != 0)
    }
  }

  @Test func psSelectsTheNamedProjectAndFiltersTheJSONRows() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-2", service: "web", index: 2, state: "stopped", started: true)
    try fixture.record("demo-web-10", service: "web", index: 10)
    try fixture.record("demo-web-1", service: "web", state: "stopped")
    try fixture.record("demo-web-run", service: "web", oneOff: true)
    try fixture.record("other-web-1", project: "other", service: "web")

    let running = try fixture.invoke(["-p", "demo", "ps", "--quiet", "web"])
    #expect(running.status == 0)
    #expect(running.output == "demo-web-10\n")
    let result = try fixture.invoke([
      "-p", "demo", "ps", "--format", "json", "--status", "running", "--filter", "status=exited",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let rows = try result.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(rows.map { $0["Name"] } == ["demo-web-10", "demo-web-2", "demo-web-run"])
    #expect(rows.map { $0["State"] } == ["running", "exited", "running"])
    #expect(rows.map { $0["LocalVolumes"] } == ["0", "0", "0"])
  }

  @Test func inventoryHidesPreStartRunnersButIncludesOneOffsWithAll() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let hook: Object = ["com.docker.compose.hook": "pre_start"]
    try fixture.record("cc-init-demo", service: "web", oneOff: true, labels: hook)
    try fixture.record(
      "cc-init-hookonly", project: "hookonly", service: "web", oneOff: true, labels: hook)
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-web-2", service: "web", index: 2, state: "stopped", started: true)
    try fixture.record(
      "demo-web-run", service: "web", state: "stopped", started: true, oneOff: true)
    try fixture.record("other-web-1", project: "other", service: "web")

    let ps = ["-p", "demo", "ps", "--quiet"]
    let running = try fixture.invoke(ps + ["web"])
    #expect(running.status == 0 && running.output == "demo-web-1\n")
    let all = try fixture.invoke(ps + ["--all", "web"])
    #expect(all.status == 0 && all.output == "demo-web-1\ndemo-web-2\ndemo-web-run\n")
    let projects = try fixture.invoke([
      "ls", "--quiet", "--all", "--filter", "name=^(demo|hookonly)$",
    ])
    #expect(projects.status == 0 && projects.output == "demo\n")
  }

  @Test func logsSelectsOwnedReplicasByTheirRecordedNumber() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-web-2", service: "web", index: 2, state: "stopped", started: true)
    try fixture.record("demo-web-run", service: "web", index: 2, oneOff: true)
    try fixture.record("demo-web-helper", service: "web", index: 2, owned: false)
    try fixture.record("other-web-2", project: "other", service: "web", index: 2)
    try fixture.record(
      "demo-legacy", service: "legacy", index: nil, state: "stopped", started: true)

    let logs = ["-p", "demo", "logs", "--no-log-prefix"]
    let all = try fixture.invoke(logs + ["web"])
    #expect(all.status == 0 && all.output == "output for demo-web-1\noutput for demo-web-2\n")
    let replica = try fixture.invoke(logs + ["--index", "2", "web"])
    #expect(replica.status == 0 && replica.output == "output for demo-web-2\n")
    let legacy = try fixture.invoke(logs + ["legacy"])
    #expect(legacy.status == 0 && legacy.output == "output for demo-legacy\n")
    let missing = try fixture.invoke(logs + ["--index", "1", "legacy"])
    #expect(missing.status == 1 && missing.output.isEmpty)
    #expect(missing.error.contains(#"service "legacy" is not running container #1"#))
  }

  @Test func psGroupsPortsForDisplayAndKeepsIndividualPublishersForRunningContainers() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let ports: [Value] = [
      ["containerPort": 87, "hostPort": 8087, "hostAddress": "127.0.0.1", "count": 2],
      ["containerPort": 443, "hostPort": 443, "hostAddress": "::1", "count": 2],
      ["containerPort": 90, "hostPort": 8090, "hostAddress": "127.0.0.1", "proto": "udp"],
    ]
    let exposed: Object = [Label.exposedPorts: "81-83,81/tcp,90/udp,91/udp,444/tcp"]
    try fixture.record("demo-web-1", service: "web", ports: ports, labels: exposed)
    try fixture.record(
      "demo-web-2", service: "web", index: 2, state: "stopped", started: true, ports: ports,
      labels: exposed)
    try fixture.record("demo-unowned-1", service: "unowned", owned: false)

    let prefix = ["-p", "demo", "ps"]
    let display =
      "81-83/tcp, 91/udp, [::1]:443-444->443-444/tcp, "
      + "127.0.0.1:8087->87/tcp, 127.0.0.1:8088->88/tcp, 127.0.0.1:8090->90/udp"
    let result = try fixture.invoke(prefix + ["--format", "json"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let row = try Value.parseJSON(result.output)
    #expect(row["Name"] == "demo-web-1")
    #expect(row["Ports"] == .string(display))
    let publishers = row["Publishers"].array
    #expect(publishers.map { $0["TargetPort"] } == [81, 82, 83, 87, 88, 90, 91, 443, 444])
    #expect(publishers.map { $0["PublishedPort"] } == [0, 0, 0, 8087, 8088, 8090, 0, 443, 444])
    #expect(
      publishers.map { $0["URL"] } == [
        "", "", "", "127.0.0.1", "127.0.0.1", "127.0.0.1", "", "::1", "::1",
      ])

    let raw = try fixture.invoke(prefix + ["--format", "raw", "web"])
    #expect(raw.status == 0 && raw.output.hasSuffix("ports: \(display)\n\n"))
    let template = try fixture.invoke(prefix + ["--format", "table {{.Service}}\\t{{.Ports}}"])
    #expect(template.status == 0 && template.output.hasSuffix("\(display)\n"))
    let stopped = try fixture.invoke(prefix + ["--status", "exited", "--format", "json"])
    try #require(stopped.status == 0, Comment(rawValue: stopped.error))
    let stoppedRow = try Value.parseJSON(stopped.output)
    #expect(stoppedRow["Name"] == "demo-web-2")
    #expect(stoppedRow["Ports"] == "")
    #expect(stoppedRow["Publishers"] == [])
  }

  @Test func inventoryPreservesPSCommandArgumentBoundaries() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web", executable: "sh",
      arguments: ["-c", "exec tail -f /dev/null", "", "has'single", "tab\tword"])
    let prefix = ["-p", "demo", "ps"]
    let table = try fixture.invoke(prefix)
    #expect(table.status == 0 && table.output.contains(#""sh -c 'exec tail -f…""#))
    let json = try fixture.invoke(prefix + ["--no-trunc", "--format", "json"])
    try #require(json.status == 0, Comment(rawValue: json.error))
    let row = try Value.parseJSON(json.output)
    #expect(row["Command"] == #""sh -c 'exec tail -f /dev/null'  has'single tab\tword""#)
  }

  @Test func inventoryReportsUptimeForPausedReplicas() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-1", service: "web", started: true, digest: "sha256:fake")
    try fixture.record("demo-web-2", service: "web", index: 2, state: "stopped")
    let project = ["-p", "demo"]
    let paused = try fixture.invoke(project + ["pause", "web"])
    try #require(paused.status == 0, Comment(rawValue: paused.error))
    let json = try fixture.invoke(project + ["ps", "--status", "paused", "--format", "json"])
    try #require(json.status == 0, Comment(rawValue: json.error))
    let row = try Value.parseJSON(json.output)
    #expect(row["State"] == "paused" && row["Name"] == "demo-web-1")
    let status = try #require(row["Status"].string)
    #expect(status.hasPrefix("Up ") && status.hasSuffix(" (Paused)"))

    let stats = ["stats", "--no-stream", "--format", "json"]
    let service = try fixture.invoke(project + stats + ["web"])
    try #require(service.status == 0, Comment(rawValue: service.error))
    let sample = try Value.parseJSON(service.output)
    #expect(sample["PIDs"] == "5")
    #expect(sample["MemUsage"] == "1.25KiB / 2MiB")

    let total = try fixture.invoke(project + stats + ["--aggregate"])
    try #require(total.status == 0, Comment(rawValue: total.error))
    let aggregate = try Value.parseJSON(total.output)
    #expect(aggregate["PIDs"] == 0 && aggregate["Containers"] == 1)
  }

  @Test func lsListsOwnedProjectsWithStableAggregationAndFilter() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", configFiles: "/compose.yaml,/override.yaml")
    try fixture.record(
      "demo-web-2", service: "web", index: 2, state: "stopped",
      started: true, configFiles: "/compose.yaml,/other.yaml")
    try fixture.record("empty-web", project: "empty", service: "web", state: "stopped")
    try fixture.record("other-web", project: "other", service: "web", owned: false)
    let result = try fixture.invoke(["ls", "--all", "--format", "json", "--filter", "name=^d|^e"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      try Value.parseJSON(result.output) == [
        [
          "Name": "demo", "Status": "exited(1), running(1)",
          "ConfigFiles": "/compose.yaml,/override.yaml,/other.yaml",
        ],
        ["Name": "empty", "Status": "created(1)", "ConfigFiles": "N/A"],
      ])
    let running = try fixture.invoke(["ls", "--quiet"])
    #expect(running.status == 0)
    #expect(running.output == "demo\n")
  }

  @Test func portSelectsAReplicaAndPrintsMappingsByPrivatePort() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record(
      "demo-web-2", service: "web", index: 2,
      ports: [
        ["containerPort": 9000, "hostPort": 19000, "hostAddress": "127.0.0.1", "proto": "udp"],
        ["containerPort": 80, "hostPort": 8080, "hostAddress": "::1", "proto": "tcp", "count": 2],
      ])
    let listing = try fixture.invoke(["-p", "demo", "port", "--index", "2", "web"])
    #expect(listing.status == 0)
    #expect(
      listing.output == "80/tcp -> [::1]:8080\n81/tcp -> [::1]:8081\n9000/udp -> 127.0.0.1:19000\n")
    let single = try fixture.invoke(["-p", "demo", "port", "--index", "2", "web", "81"])
    #expect(single.status == 0)
    #expect(single.output == "[::1]:8081\n")
  }

  @Test func portFiltersProtocolsAndOmitsExposedPortsWithoutHostBindings() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-unowned-web", service: "web", index: 0, owned: false)
    try fixture.record(
      "demo-web-1", service: "web",
      ports: [
        ["containerPort": 81, "hostPort": 0, "proto": "tcp"],
        ["containerPort": 90, "hostPort": 8090, "hostAddress": "127.0.0.1", "proto": "udp"],
      ], labels: [Label.exposedPorts: "81-83"])
    let prefix = ["-p", "demo", "port"]
    let udp = try fixture.invoke(prefix + ["--protocol", "UDP", "web"])
    #expect(udp.status == 0 && udp.output == "90/udp -> 127.0.0.1:8090\n")
    let anyProtocol = try fixture.invoke(prefix + ["--protocol=", "web", "90"])
    #expect(anyProtocol.status == 0 && anyProtocol.output == "127.0.0.1:8090\n")
    let unmatched = try fixture.invoke(prefix + ["--protocol", "sctp", "web"])
    #expect(unmatched.status == 0 && unmatched.output.isEmpty)
    let exposed = try fixture.invoke(prefix + ["web", "82"])
    #expect(exposed.status != 0)
    #expect(exposed.error.contains("no port 82/tcp for container demo-web-1: 90/udp"))
    try fixture.record(
      "demo-db-1", service: "db", ports: [["containerPort": 6379, "hostPort": 0, "proto": "tcp"]])
    let onlyExposed = try fixture.invoke(prefix + ["db"])
    #expect(onlyExposed.status == 0 && onlyExposed.output.isEmpty)
    let missingBinding = try fixture.invoke(prefix + ["db", "6379"])
    #expect(missingBinding.status == 1 && missingBinding.output.isEmpty)
    #expect(missingBinding.error == "no port 6379/tcp for container demo-db-1\n")
    let replica = try fixture.invoke(prefix + ["--index", "2", "web"])
    #expect(
      replica.status != 0 && replica.error.contains(#"service "web" is not running container #2"#))
  }

  @Test func inventoryRetainsFullNamesAndQuietIDsWhenFormattingShortIDs() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let id = String(repeating: "a", count: 64)
    let name = "demo-web-long-replica"
    try fixture.record(id, service: "web")
    try fixture.record(name, service: "named")
    let project = ["-p", "demo"]
    let fields = ["--format", "{{.ID}}|{{.Name}}"]
    for arguments in [["ps"], ["stats", "--no-stream"]] {
      let short = try fixture.invoke(project + arguments + fields)
      #expect(short.status == 0 && short.output == "aaaaaaaaaaaa|\(id)\n\(name)|\(name)\n")
      let full = try fixture.invoke(project + arguments + fields + ["--no-trunc"])
      #expect(full.status == 0 && full.output == "\(id)|\(id)\n\(name)|\(name)\n")
    }
    let quiet = try fixture.invoke(project + ["ps", "--quiet", "web"])
    #expect(quiet.status == 0 && quiet.output == "\(id)\n")
    let container = try fixture.invoke(
      project + ["stats", "--no-stream", "--format", "{{.Container}}", "web"])
    #expect(container.status == 0 && container.output == "\(id)\n")
  }

  @Test func lsDistinguishesEmptyProjectLabelFromMissingProjectLabel() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let flags = ["ls", "--format", "json"]
    let empty = try fixture.invoke(flags)
    try #require(empty.status == 0, Comment(rawValue: empty.error))
    #expect(try Value.parseJSON(empty.output) == [])

    try fixture.record("unlabeled", service: nil, labels: [Label.project: .null])
    try fixture.record("empty-project-hashless", project: "", service: nil, owned: false)
    try fixture.record(
      "empty-project-workload", project: "", service: nil, configFiles: "/compose.yaml")
    let labeled = try fixture.invoke(flags)
    try #require(labeled.status == 0, Comment(rawValue: labeled.error))
    #expect(
      try Value.parseJSON(labeled.output) == [
        ["Name": "", "Status": "running(1)", "ConfigFiles": "/compose.yaml"]
      ])
  }

  @Test func listingProjectsAcceptsAnEmptyNameFilterAndUppercaseJSON() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", configFiles: "/compose.yaml")
    let result = try fixture.invoke(["ls", "--format", "JSON", "--filter", "name="])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(try Value.parseJSON(result.output).array.first?["Name"] == "demo")
    let invalid = try fixture.invoke(["ls", "--filter", "status=running"])
    #expect(invalid.status != 0 && invalid.error.contains("invalid filter 'status'"))
  }

  @Test func listingProjectsNormalizesFilterKeysAndValuesAndIgnoresEmptyOptions() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", configFiles: "/compose.yaml")
    try fixture.record("other-app-1", project: "other", service: "app")
    let flags = ["ls", "--quiet"]
    let normalized = try fixture.invoke(
      flags + ["--filter=", "--filter", " NaMe = ^demo$ ", "--filter", "name=missing"])
    #expect(normalized.status == 0 && normalized.output == "demo\n")
    let empty = try fixture.invoke(flags + ["--filter="])
    #expect(empty.status == 0 && empty.output == "demo\nother\n")
    let invalid = try fixture.invoke(flags + ["--filter", "=demo"])
    #expect(invalid.status != 0 && invalid.error.contains("invalid filter ''"))
    let malformed = try fixture.invoke(flags + ["--filter", "status=running", "--filter", "name"])
    #expect(malformed.status != 0 && malformed.error.contains("bad format of filter"))
  }

  @Test func volumesScopeServiceMountsToRunningContainersIncludingOneOffs() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    for volume in ["live", "offline", "oneoff"] { try fixture.volume(volume, labels: [:]) }
    func mount(_ name: String) -> [Value] { [["type": ["volume": ["name": .string(name)]]]] }
    try fixture.record("demo-web-1", service: "web", mounts: mount("live"))
    try fixture.record(
      "demo-web-2", service: "web", state: "stopped", started: true, mounts: mount("offline"))
    try fixture.record("demo-web-run", service: "web", oneOff: true, mounts: mount("oneoff"))
    let prefix = ["-p", "demo", "volumes", "--quiet"]
    let scoped = try fixture.invoke(prefix + ["web"])
    #expect(scoped.status == 0 && scoped.output == "live\noneoff\n")
    let all = try fixture.invoke(prefix)
    #expect(all.status == 0 && all.output == "live\noffline\noneoff\n")
  }

  @Test func volumesValidatesServicePatternsButMatchesLiteralLabels() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try Data("services: {web: {image: alpine:3}}\n".utf8)
      .write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    try fixture.volume("live", labels: [:])
    try fixture.record(
      "demo-web-1", service: "web", mounts: [["type": ["volume": ["name": "live"]]]])
    let flags = ["-p", "demo", "-f", "compose.yaml", "volumes", "--quiet"]
    let exact = try fixture.invoke(flags + ["web"])
    #expect(exact.status == 0 && exact.output == "live\n")
    let pattern = try fixture.invoke(flags + ["w*"])
    #expect(pattern.status == 0 && pattern.output.isEmpty)
    let missing = try fixture.invoke(flags + ["db*"])
    #expect(missing.status != 0 && missing.output.isEmpty)
    #expect(missing.error.contains("no such service: db*"))
  }

  @Test func imagesSelectOrphanServicesAndKeepDigestReferencesUntagged() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let digest = "sha256:" + String(repeating: "a", count: 64)
    try fixture.record(
      "demo-old-1", service: "old", state: "stopped",
      image: "docker.io/library/alpine:3@\(digest)", digest: digest)
    try fixture.record("demo-anonymous", service: nil, image: digest, digest: digest)
    try Data("name: demo\nservices: {web: {image: alpine:3}}\n".utf8)
      .write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    let result = try fixture.invoke(["images", "--format", "json", "old"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let row = try #require(Value.parseJSON(result.output).array.first)
    #expect(row["ContainerName"] == "demo-old-1" && row["Repository"] == "alpine")
    #expect(row["Tag"] == "" && row["ID"] == .string(digest))
    let all = try fixture.invoke(["images", "--format", "json"])
    let rows = try Value.parseJSON(all.output).array
    #expect(rows.map { $0["ContainerName"] } == ["demo-anonymous", "demo-old-1"])
    #expect(rows.first?["Repository"] == "" && rows.first?["Tag"] == "")
    let table = try fixture.invoke(["images", "old"])
    #expect(table.status == 0 && table.output.contains("<none>"))
  }

  @Test func imagesUseTheContainersPlatformVariant() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let digest = "sha256:" + String(repeating: "a", count: 64)
    let arm64: Value = ["os": "linux", "architecture": "arm64"]
    var arm64v8 = arm64
    arm64v8["variant"] = "v8"
    var arm64v9 = arm64
    arm64v9["variant"] = "v9"
    try fixture.record("demo-web-1", service: "web", digest: digest, platform: arm64v8)
    try fixture.record(
      "demo-web-run", service: "web", oneOff: true, digest: digest, platform: arm64v9)
    let images: Value = [
      [
        "configuration": ["descriptor": ["digest": .string(digest)]],
        "variants": [
          ["platform": arm64, "size": 1024, "config": ["created": "2025-12-31T23:59:59Z"]],
          ["platform": arm64v9, "size": 4096, "config": ["created": "2026-01-01T00:00:00Z"]],
        ],
      ]
    ]
    try Data(images.json().utf8).write(to: fixture.directory.appendingPathComponent("images.json"))
    let result = try fixture.invoke(["-p", "demo", "images", "--format", "json", "web"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let rows = try Value.parseJSON(result.output).array
    #expect(rows.map { $0["ContainerName"] } == ["demo-web-1", "demo-web-run"])
    #expect(rows.map { $0["Platform"] } == ["linux/arm64/v8", "linux/arm64/v9"])
    #expect(rows.map { $0["Size"] } == [1024, 4096])
    #expect(rows.map { $0["Created"] } == ["2025-12-31T23:59:59Z", "2026-01-01T00:00:00Z"])
  }

  @Test func portPrefersRegularReplicasAndRequiresAnExplicitReplicaLabel() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-web-2", service: "web", index: 2,
      ports: [["containerPort": 81, "hostPort": 8081]])
    try fixture.record(
      "demo-web-run", service: "web", index: 1, oneOff: true,
      ports: [["containerPort": 82, "hostPort": 8082]])
    try fixture.record(
      "demo-old-1", service: "old", index: nil,
      ports: [["containerPort": 83, "hostPort": 8083]])
    let prefix = ["-p", "demo", "port"]
    for arguments in [[], ["--index", "-1"]] {
      let primary = try fixture.invoke(prefix + arguments + ["web"])
      #expect(primary.status == 0 && primary.output == "81/tcp -> 0.0.0.0:8081\n")
    }
    let oneOff = try fixture.invoke(prefix + ["--index", "1", "web"])
    #expect(oneOff.status == 0 && oneOff.output == "82/tcp -> 0.0.0.0:8082\n")
    let noLabel = try fixture.invoke(prefix + ["--index", "1", "old"])
    #expect(noLabel.status != 0 && noLabel.error.contains("container #1"))
  }

  @Test func topAndPortExcludePreStartRunnersAndIncludeUserOneOffs() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let hook: Object = ["com.docker.compose.hook": "pre_start"]
    try fixture.record("cc-init-demo-web", service: "web", oneOff: true, labels: hook)
    try fixture.record("cc-init-demo-cache", service: "cache", oneOff: true, labels: hook)
    try fixture.record(
      "demo-web-run", service: "web", oneOff: true,
      ports: [["containerPort": 80, "hostPort": 8080, "hostAddress": "127.0.0.1"]])

    let top = try fixture.invoke(["-p", "demo", "top", "web"])
    try #require(top.status == 0, Comment(rawValue: top.error))
    #expect(top.output.split(separator: "\n").count == 2)
    #expect(top.output.contains("tail -f /dev/null"))
    let empty = try fixture.invoke(["-p", "demo", "top", "cache"])
    #expect(empty.status == 0 && empty.output.isEmpty)

    let port = try fixture.invoke(["-p", "demo", "port", "web", "80"])
    #expect(port.status == 0 && port.output == "127.0.0.1:8080\n")
    let unavailable = try fixture.invoke(["-p", "demo", "port", "cache", "80"])
    #expect(unavailable.status == 1 && unavailable.output.isEmpty)
    #expect(unavailable.error == #"service "cache" is not running"# + "\n")
  }

  @Test func topSelectsRunningReplicasAndOmitsItsOwnProcess() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-old-10", service: "old", index: 10)
    try fixture.record("demo-old-2", service: "old", index: 2)
    try fixture.record("demo-old-run", service: "old", index: nil, oneOff: true)
    try fixture.record("demo-old-stopped", service: "old", state: "stopped")
    try fixture.record("demo-old-unowned", service: "old", owned: false)
    try Data("name: demo\nservices: {web: {image: alpine:3}}\n".utf8)
      .write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    let result = try fixture.invoke(["top", "old"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      Set(result.calls.map { $0[1] }) == ["demo-old-10", "demo-old-2", "demo-old-run"])
    let lines = result.output.split(separator: "\n")
    #expect(
      lines.first?.split(whereSeparator: \.isWhitespace) == [
        "SERVICE", "#", "UID", "PID", "PPID", "CMD",
      ])
    #expect(
      lines.dropFirst().map { $0.split(whereSeparator: \.isWhitespace).prefix(2).last }
        == ["10", "2", "root"])
    #expect(lines.dropFirst().allSatisfy { $0.contains("tail -f /dev/null") })
    #expect(!result.output.contains("ps -o"))
    try Data().write(to: fixture.directory.appendingPathComponent("top-without-shell"))
    let fallback = try fixture.invoke(["top", "old"])
    #expect(fallback.status == 0 && fallback.output == result.output)
    #expect(fallback.calls.count == 6)
  }

  @Test func topFindsBusyBoxOutsidePathAndKeepsTheGuestUser() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-tools-1", service: "tools", executable: "/tools/busybox",
      arguments: ["tail", "-f", "/dev/null"])
    let applets = fixture.directory.appendingPathComponent("top-applets")
    try Data("sh\nps\ntail\n".utf8).write(to: applets)
    let result = try fixture.invoke(["-p", "demo", "top", "tools"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let lines = result.output.split(separator: "\n")
    #expect(lines.count == 2)
    #expect(
      lines.last?.split(whereSeparator: \.isWhitespace) == [
        "tools", "1", "1001", "1", "0", "/tools/busybox", "tail", "-f", "/dev/null",
      ])
    #expect(!result.calls.contains { $0.contains("--user") })

    try Data("sh\ntail\n".utf8).write(to: applets)
    let missing = try fixture.invoke(["-p", "demo", "top", "tools"])
    #expect(missing.status == 1 && missing.output.isEmpty)
    #expect(missing.error.contains("failed to find target executable ps"))
    #expect(!missing.calls.contains { $0.contains("--user") })
  }

  @Test func projectStatsAllowLegacyFormatsAndReportEmptySamples() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-anonymous", service: nil)
    let prefix = ["stats", "--no-stream", "--all-projects", "--format"]
    for format in ["json", "JSON", "{{json.}}"] {
      let result = try fixture.invoke(prefix + [format])
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(
        result.output
          == #"{"Project":"demo","Name":"demo-anonymous","CPUPerc":"0.00%","MemUsage":"0B / 0B","MemPerc":"0.00%","NetIO":"0B / 0B","BlockIO":"0B / 0B","PIDs":0}"#
          + "\n")
    }
    let pretty = try fixture.invoke(prefix + ["pretty"])
    #expect(pretty.status == 0 && pretty.output.hasPrefix("PROJECT"))
    let service = try fixture.invoke(
      ["-p", "demo", "stats", "--no-stream", "--format", "{{.NetIO}}|{{.MemUsage}}"])
    #expect(service.status == 0 && service.output == "--|-- / --\n")
  }

  @Test func aggregateStatsUsesComposeJSONFieldOrder() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let result = try fixture.invoke(
      ["-p", "demo", "stats", "--no-stream", "--aggregate", "--format", "json"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.output
        == #"{"Project":"demo","Containers":1,"CPUPerc":"25.00%","MemUsage":"1.25KiB","NetIO":"1.5kB / 2kB","BlockIO":"0B / 0B","PIDs":5}"#
        + "\n")
  }

  @Test(arguments: [false, true], [false, true])
  func streamingStatsFollowsRunningContainersThroughEmptyPolls(_ projects: Bool, _ terminal: Bool)
    throws
  {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let allProjects = projects && terminal
    let first = allProjects ? "other-app-1" : "demo-web-1"
    let second = "demo-web-2"
    let firstProject = allProjects ? "other" : "demo"
    if !projects {
      try fixture.record("other-web-1", project: "other", service: "web")
      try fixture.record("demo-worker-1", service: "worker")
    }
    func startAfterNextPoll(_ id: String, project: String, index: Int) throws {
      try FileManager.default.createDirectory(
        at: fixture.directory.appendingPathComponent("stats-transitions/\(index)"),
        withIntermediateDirectories: true)
      try fixture.record(
        id, project: project, service: "web", index: index,
        destination: "stats-transitions/\(index)/\(id).json")
    }
    try startAfterNextPoll(first, project: firstProject, index: 1)

    let arguments =
      allProjects
      ? ["stats", "--all-projects"]
      : projects
        ? ["-p", "demo", "stats", "--aggregate", "--format", "json"]
        : ["-p", "demo", "stats", "web"]
    let end = "\u{1B}[J"
    let firstRow = projects && !terminal ? #""PIDs":5}"# : first
    let secondRow = projects && !terminal ? #""PIDs":7}"# : second
    var stopped = false
    let output = try fixture.streamingStats(arguments, terminal: terminal) { output in
      if !stopped && output.contains(firstRow) {
        try fixture.record(first, project: firstProject, service: "web", state: "stopped")
        try startAfterNextPoll(second, project: "demo", index: 2)
        stopped = true
      }
      if !projects { return output.components(separatedBy: end).count >= 5 }
      if !terminal { return output.contains(secondRow + "\n") }
      return output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .dropLast().contains { $0.contains(secondRow) }
    }

    if allProjects {
      let frames = output.components(separatedBy: "\u{1B}[H" + end).dropFirst()
      try #require(frames.count == 4)
      #expect(frames.allSatisfy { $0.hasPrefix("PROJECT") })
      #expect(frames.map { $0.contains(firstRow) } == [false, true, false, false])
      #expect(frames.map { $0.contains(secondRow) } == [false, false, false, true])
      #expect(frames[frames.startIndex + 1].contains("other"))
      #expect(frames[frames.startIndex + 3].contains("demo"))
    } else if projects {
      #expect(!output.contains("\u{1B}"))
      let rows = try output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
      #expect(rows.map { $0["Project"] } == ["demo", "demo"])
      #expect(rows.map { $0["PIDs"] } == [.int(5), .int(7)])
    } else {
      let frames = Array(output.components(separatedBy: end).dropLast())
      try #require(frames.count == 4)
      #expect(frames.allSatisfy { $0.hasPrefix("\u{1B}[HCONTAINER ID") && $0.contains("\u{1B}[K") })
      #expect(frames.map { $0.contains(firstRow) } == [false, true, false, false])
      #expect(frames.map { $0.contains(secondRow) } == [false, false, false, true])
      #expect(!output.contains("other-web-1") && !output.contains("demo-worker-1"))
    }
  }

  @Test(arguments: ["last", "removed", "replaced", "restarted", "unchanged", "unrelated"])
  func statsWhenAContainerDisappearsBeforeSampling(_ change: String) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let missing = "demo-web-1"
    try fixture.record(missing, service: "web", started: true)
    if change != "last" {
      try fixture.record("demo-web-2", service: "web", index: 2, started: true)
    }
    if change == "replaced" || change == "restarted" {
      try fixture.record(
        missing, service: "web", started: true, destination: "replacement.json",
        createdAt: change == "restarted" ? "2025-12-31T23:59:59Z" : "2026-01-01T00:00:05Z",
        startedAt: "2026-01-01T00:00:06Z")
    }
    if change != "unchanged" {
      try Data().write(to: fixture.directory.appendingPathComponent("remove-during-stats"))
    }
    let failure =
      change == "unrelated" ? "Error: unavailable service" : "Error: no such container: \(missing)"
    if change != "restarted" {
      try Data((failure + "\n").utf8).write(
        to: fixture.directory.appendingPathComponent("stats-failure"))
    }
    let result = try fixture.invoke([
      "-p", "demo", "stats", "--no-stream", "--format", "{{.Name}} {{.PIDs}}",
    ])
    if change == "unchanged" || change == "unrelated" {
      #expect(result.status != 0 && result.output.isEmpty)
      #expect(result.error.contains(failure))
      return
    }
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == (change == "last" ? "" : "demo-web-2 7\n"))
    #expect(result.error.isEmpty)
    #expect(result.calls.allSatisfy { $0.count > 4 })
  }

  @Test func statsNoStreamUsesServiceLabelsAndReturnsAnEmptySnapshot() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try """
    name: demo
    services:
      web:
        image: alpine
    """.write(
      to: fixture.directory.appendingPathComponent("compose.yaml"), atomically: true,
      encoding: .utf8)
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-web-2", service: "former-service", index: 2)
    let flags = ["stats", "--no-stream", "--format", "{{.Name}}"]
    let absent = try fixture.invoke(flags + ["absent"])
    #expect(absent.status == 0 && absent.output.isEmpty && absent.error.isEmpty)
    #expect(absent.calls.isEmpty)
    let former = try fixture.invoke(flags + ["former-service"])
    #expect(former.status == 0 && former.output == "demo-web-2\n")
    let invalidProjectView = try fixture.invoke(["stats", "--aggregate", "absent"])
    #expect(invalidProjectView.status != 0 && invalidProjectView.calls.isEmpty)
    let allProjects = ["stats", "--no-stream", "--all-projects"]
    let restricted = try fixture.invoke(["-p", "demo"] + allProjects)
    #expect(restricted.status != 0 && restricted.calls.isEmpty)
    let unrestricted = try fixture.invoke(["-p", ""] + allProjects)
    #expect(unrestricted.status == 0 && unrestricted.output.hasPrefix("PROJECT"))
    #expect(unrestricted.output.contains("demo-web-1"))
  }

  @Test func execForwardsGuestArgumentsAndExitStatus() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-web-2", service: "web", index: 2)
    let result = try fixture.invoke([
      "-p", "demo", "exec", "-T", "--interactive=false", "--index", "2", "--env", "KEY",
      "web", "printf", "--", "--detach", "", "two words", "-n",
    ])
    #expect(result.status == 42)
    #expect(
      result.calls == [
        [
          "exec", "--env", "KEY=from environment", "demo-web-2", "printf",
          "--", "--detach", "", "two words", "-n",
        ]
      ])
  }

  @Test(arguments: [
    (["attach", "--no-stdin", "web"], "is not running"),
    (["exec", "-T", "--detach", "--index=1", "web", "true"], "is not running"),
    (["--dry-run", "commit", "web", "test/snapshot"], "no container found"),
    (["export", "web"], "no container found"),
  ])
  func directOperationsRejectAPreStartRunner(_ command: [String], _ diagnostic: String) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "cc-init-web", service: "web", oneOff: true, labels: ["com.docker.compose.hook": "pre_start"])

    let result = try fixture.invoke(["-p", "demo"] + command)
    #expect(
      result.status == 1 && result.error.contains(diagnostic), Comment(rawValue: result.error))
    #expect(result.output.isEmpty && result.calls.isEmpty)
  }

  @Test func execSelectsOwnedReplicasAndUserOneOffs() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "cc-init-web", service: "web", oneOff: true, labels: ["com.docker.compose.hook": "pre_start"])
    try fixture.record("demo-web-run", service: "web", oneOff: true)

    let exec = ["-p", "demo", "exec", "-T", "--detach"]
    let command = ["web", "true"]
    for index in [[], ["--index=0"], ["--index=-1"]] {
      let fallback = try fixture.invoke(exec + index + command)
      #expect(fallback.status == 0)
      #expect(fallback.calls == [["exec", "--detach", "demo-web-run", "true"]])
    }

    try fixture.record("demo-manual", service: "web", index: nil, owned: false)
    try fixture.record("demo-web-2", service: "web", index: 2)
    let missing = try fixture.invoke(exec + ["--index=1"] + command)
    #expect(missing.status == 1 && missing.error.contains("(replica 1) is not running"))
    #expect(missing.calls.isEmpty)

    for index in [[], ["--index=2"]] {
      let result = try fixture.invoke(exec + index + command)
      #expect(result.status == 0)
      #expect(result.calls == [["exec", "--detach", "demo-web-2", "true"]])
    }

    try fixture.record("demo-web-1", service: "web", index: 1)
    let explicit = try fixture.invoke(exec + ["--index=1"] + command)
    #expect(explicit.status == 0)
    #expect(explicit.calls == [["exec", "--detach", "demo-web-1", "true"]])
  }

  @Test func explicitIndexRequiresAReplicaNumberForExecAndCopy() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-unnumbered", service: "web", index: nil)
    try fixture.record("demo-web-znumbered", service: "web", index: 1)

    let exec = try fixture.invoke([
      "-p", "demo", "exec", "-T", "--interactive=false", "--index", "1", "web", "true",
    ])
    #expect(exec.status == 42)
    #expect(exec.calls == [["exec", "demo-web-znumbered", "true"]])

    let copy = try fixture.invoke(["-p", "demo", "cp", "--index", "1", "web:/file", "-"])
    #expect(copy.status == 42)
    #expect(copy.error.contains("could not archive demo-web-znumbered:/file"))
  }

  @Test func execCanReplaceOrRemoveInheritedEnvironmentVariables() throws {
    let container = try ContainerRecord([
      "id": "demo-web-1", "status": ["state": "running"],
      "configuration": ["initProcess": ["environment": ["APP=service", "REMOVE=old"]]],
    ])
    let options = try Options.parse([
      "exec", "-T", "--interactive=false", "-e", "APP=first", "-e", "REMOVE",
      "-e", "APP=two words", "-e", "KEY", "web", "printenv", "APP",
    ])
    let environment = try ExecEnvironment(
      options.values("env"), environment: ["KEY": "from environment"])
    let invocation = environment.invocation(
      for: container, options: ["--detach"], command: Array(options.arguments.dropFirst()))
    try #require(invocation.first == NativeCommand.exec.rawValue)
    let request = try NativeExec.parse(Array(invocation.dropFirst()))
    #expect(request.detach && request.id == "demo-web-1")
    let process = try request.configuration(
      inheriting: ProcessConfiguration(
        executable: "web", arguments: [],
        environment: [
          "APP=service", "REMOVE=old", "KEEP=one", "APP=duplicate", "KEY=previous",
        ], workingDirectory: "/work", user: .id(uid: 42, gid: 43), supplementalGroups: [80]))
    #expect(process.environment == ["KEEP=one", "APP=two words", "KEY=from environment"])
    #expect(process.executable == "printenv" && process.arguments == ["APP"])
    #expect(process.user == .id(uid: 42, gid: 43))
    #expect(process.supplementalGroups == [80])
    #expect(process.workingDirectory == "/work")
  }

  @Test func execInheritsUserAndDirectoryWhenOverridesAreEmpty() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let empty = try fixture.invoke(["-p", "demo", "exec", "-T", "-w", "", "-u", "", "web", "pwd"])
    #expect(empty.status == 42)
    #expect(empty.calls == [["exec", "--interactive", "demo-web-1", "pwd"]])

    let explicit = try fixture.invoke([
      "-p", "demo", "exec", "-T", "-w", "/a path", "-u", "1234:1235", "web", "pwd",
    ])
    #expect(
      explicit.calls == [
        ["exec", "--interactive", "--user=1234:1235", "--workdir", "/a path", "demo-web-1", "pwd"]
      ])

    let relative = try fixture.invoke(["-p", "demo", "exec", "-T", "-w", "relative", "web", "pwd"])
    #expect(relative.status == 128 && relative.calls.isEmpty)
    #expect(relative.error.contains("absolute"))
  }

  @Test func inventoryOperationsDoNotActivateTargetProfilesDuringProjectDiscovery() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let definition = """
      name: demo
      services:
        app: {image: example.invalid/app}
        tool: {image: example.invalid/tool, profiles: [dev]}
        broken: {image: example.invalid/broken, profiles: [dev], depends_on: [missing]}
      """
    try definition.write(
      to: fixture.directory.appendingPathComponent("compose.yaml"), atomically: true,
      encoding: .utf8)
    try fixture.record("demo-tool-1", service: "tool")
    try fixture.record("other-tool-1", project: "other", service: "tool")
    for (arguments, call) in [
      (["export", "tool"], ["export", "demo-tool-1"]),
      (["exec", "-T", "-d", "tool", "true"], ["exec", "--detach", "demo-tool-1", "true"]),
    ] {
      let result = try fixture.invoke(arguments)
      #expect(result.status == 0, Comment(rawValue: result.error))
      #expect(result.calls == [call])
      let enabled = try fixture.invoke(["--profile", "dev"] + arguments)
      #expect(enabled.status == 1 && enabled.error.contains("missing"))
      #expect(enabled.calls.isEmpty)
    }
  }

  @Test func detachedExecDoesNotAttachInputOrPrintTheNativeContainerID() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    let result = try fixture.invoke(["-p", "demo", "exec", "-T", "-d", "-i", "web", "cat"])
    #expect(result.status == 0 && result.output.isEmpty)
    #expect(result.calls == [["exec", "--detach", "demo-web-1", "cat"]])
  }

  @Test(arguments: [false, true])
  func timedFollowWaitsForTheFirstNativeStart(_ starts: Bool) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try Data("name: demo\nservices:\n  web: {image: alpine}\n".utf8).write(
      to: fixture.directory.appendingPathComponent("compose.yaml"))
    try fixture.record("demo-web-1", service: "web", state: "stopped")
    try Data().write(to: fixture.directory.appendingPathComponent("no-native-log-demo-web-1"))
    if starts {
      let transition = "wait-transitions/1"
      try FileManager.default.createDirectory(
        at: fixture.directory.appendingPathComponent(transition), withIntermediateDirectories: true)
      try fixture.record(
        "demo-web-1", service: "web", started: true, destination: "\(transition)/demo-web-1.json")
    }
    let until = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3))
    let result = try fixture.invoke(["logs", "--follow", "--timestamps", "--until", until, "web"])
    #expect(result.output.isEmpty)
    #expect(result.calls == [["logs", "-n", "1", "demo-web-1"]])
    if starts {
      #expect(result.status != 0 && result.error.contains("no timestamped output for demo-web-1"))
    } else {
      #expect(result.status == 0 && result.error.isEmpty)
    }
  }

  @Test func logsFollowEachRunningServiceAndReadStoppedSnapshots() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-api-1", service: "api")
    try fixture.record("demo-api-run", service: "api", oneOff: true)
    try fixture.record("demo-web-1", service: "web")
    try fixture.record("demo-job-1", service: "job", state: "stopped", started: true)
    try Data().write(to: fixture.directory.appendingPathComponent("remove-after-log-demo-job-1"))
    let result = try fixture.invoke(["-p", "demo", "logs", "--follow", "--tail", "2", "--no-color"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      Set(result.calls)
        == Set([
          ["logs", "-n", "2", "--follow", "demo-api-1"],
          ["logs", "-n", "2", "--follow", "demo-web-1"],
          ["logs", "-n", "2", "demo-job-1"],
        ]))
    #expect(
      Set(result.output.split(separator: "\n")) == [
        "api-1  | output for demo-api-1", "job-1  | output for demo-job-1",
        "web-1  | output for demo-web-1",
      ])
  }

  @Test func logsFinishWhenTheLastGuestStopsEvenIfTheNativeFollowerStaysOpen() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-task-1", service: "task", started: true)
    try fixture.record(
      "demo-task-1", service: "task", state: "stopped", started: true,
      destination: "stopped-on-follow")
    let result = try fixture.invoke(["-p", "demo", "logs", "--follow", "--no-log-prefix"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "output for demo-task-1\n")
  }

  @Test func cpChecksRunningTargetsBeforeCopyingToReplicas() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web", state: "stopped", started: true)
    try fixture.record("demo-web-2", service: "web", index: 2)
    let rejected = try fixture.invoke(["-p", "demo", "cp", "./local file", "web:dest/"])
    #expect(rejected.status != 0)
    #expect(rejected.error.contains("demo-web-1"))
    #expect(rejected.calls.isEmpty)

  }

  @Test func dryRunSkipsNativeOperationsAndRedactsExecPayload() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-web-1", service: "web")
    for arguments in [
      ["exec", "--detach", "web", "false"], ["top", "web"], ["logs", "--follow", "web"],
      ["cp", "web:/source", "./local"],
    ] {
      let result = try fixture.invoke(["-p", "demo", "--dry-run"] + arguments)
      #expect(result.status == 0, Comment(rawValue: result.error))
      #expect(result.calls.isEmpty)
      #expect(result.error.contains("[dry-run]"))
    }
    let sensitive = ["--env", "TOKEN=fixture-env-value", "web", "tool", "--name", "fixture-arg"]
    for flags in [["--detach"], ["--no-tty"]] {
      let exec = try fixture.invoke(["-p", "demo", "--dry-run", "exec"] + flags + sensitive)
      #expect(exec.calls.isEmpty && exec.output.isEmpty)
      #expect(!exec.error.contains("fixture-env-value") && !exec.error.contains("fixture-arg"))
      if flags == ["--detach"] {
        #expect(exec.status == 0 && exec.error.contains("container exec demo-web-1"))
      } else {
        #expect(exec.status != 0 && exec.error.contains("interactive exec is not supported"))
      }
    }
  }

  @Test func dryRunValidatesWaitTargetsBeforeRejectingTheOperation() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try "services: {web: {image: alpine:3}}".write(
      to: fixture.directory.appendingPathComponent("compose.yaml"), atomically: true,
      encoding: .utf8)
    try Data("this is not an inventory record".utf8).write(
      to: fixture.directory.appendingPathComponent("records/unreadable.json"))
    let missing = try fixture.invoke(["--dry-run", "wait"])
    #expect(missing.status == 1 && missing.calls.isEmpty)
    #expect(missing.error.contains("requires at least 1 argument"))
    for (flags, service, diagnostic) in [
      ([], "web", "wait is not supported in dry-run mode"),
      (["-p", "demo"], "web", "wait is not supported in dry-run mode"),
      ([], "absent", "no such service: absent"),
      (["-f", "missing.yaml"], "web", "missing.yaml"),
    ] {
      let wait = try fixture.invoke(flags + ["--dry-run", "wait", "--down-project", service])
      #expect(wait.status == 1 && wait.calls.isEmpty && wait.output.isEmpty)
      #expect(wait.error.contains(diagnostic), Comment(rawValue: wait.error))
    }
  }

  @Test func dryRunRejectsBridgeWithoutOpeningProjectOrOutput() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let output = fixture.directory.appendingPathComponent("existing-output")
    let marker = Data("keep existing bytes".utf8)
    try marker.write(to: output)
    for arguments in [
      ["convert", "--output", output.path, "--yes"],
      ["transformations", "create", "new-output"], ["transformations", "ls"],
    ] {
      let result = try fixture.invoke(["-f", "missing.yaml", "--dry-run", "bridge"] + arguments)
      #expect(result.status != 0 && result.calls.isEmpty && result.output.isEmpty)
      #expect(result.error.contains("--dry-run is not supported by bridge"))
    }
    #expect(try Data(contentsOf: output) == marker)
    #expect(
      !manager.fileExists(atPath: fixture.directory.appendingPathComponent("new-output").path))
  }

  @Test func dryRunConfigPreviewsExplicitFileOutputWithoutWritingOrShowingContents() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let yaml = fixture.directory.appendingPathComponent("compose.yaml")
    try Data("services: {web: {image: alpine:3, environment: {TOKEN: fixture-private-value}}}".utf8)
      .write(to: yaml)
    let previous = fixture.directory.appendingPathComponent("previous.yaml")
    let marker = Data("previous contents".utf8)
    try marker.write(to: previous)
    for file in ["previous.yaml", "new.yaml", "-"] {
      let preview = try fixture.invoke(["--dry-run", "config", "-o", file])
      #expect(preview.status == 0 && preview.calls.isEmpty && preview.output.isEmpty)
      #expect(preview.error.contains("[dry-run] write \(file)"))
      #expect(!preview.error.contains("fixture-private-value"))
    }
    #expect(try Data(contentsOf: previous) == marker)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("new.yaml").path)
    )
    #expect(
      !FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("-").path))
    let stdout = try fixture.invoke(["--dry-run", "config"])
    #expect(stdout.status == 0 && stdout.output.contains("fixture-private-value"))
  }

  @Test func dryRunForegroundUpAndRunPlanCreationBeforeInteractiveWork() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let yaml = fixture.directory.appendingPathComponent("compose.yaml")
    try Data(
      "services: {web: {image: alpine:3, network_mode: none, attach: false, pull_policy: never}}"
        .utf8
    ).write(to: yaml)
    let flags = ["--dry-run", "-p", "round6-dryrun"]
    let foreground = try fixture.invoke(flags + ["up"])
    #expect(foreground.status == 0, Comment(rawValue: foreground.error))
    #expect(foreground.error.contains("container create round6-dryrun-web-1"))
    #expect(!foreground.error.contains("container start"))
    #expect(foreground.output.contains("interactive run is not supported in dry-run mode"))
    for mode in ["--wait", "--detach"] {
      let detached = try fixture.invoke(flags + ["up", mode])
      #expect(detached.status == 0, Comment(rawValue: detached.error))
      #expect(detached.error.contains("container start round6-dryrun-web-1"))
      #expect(!detached.output.contains("interactive run"))
      #expect(detached.calls.allSatisfy { $0.starts(with: ["image", "inspect"]) })
    }

    let run = ["--name", "round6-preview", "web", "tool", "--name", "fixture-arg"]
    let attached = try fixture.invoke(flags + ["run", "-T"] + run)
    #expect(attached.status != 0, Comment(rawValue: attached.error))
    #expect(attached.error.contains("container run round6-preview"))
    #expect(attached.error.contains("interactive run is not supported"))
    #expect(!attached.error.contains("fixture-arg"))
    let detached = try fixture.invoke(flags + ["run", "--detach"] + run)
    #expect(detached.status == 0, Comment(rawValue: detached.error))
    #expect(detached.error.contains("container start round6-preview"))
    #expect(!detached.error.contains("fixture-arg"))
    #expect(
      (foreground.calls + attached.calls + detached.calls).allSatisfy {
        $0.starts(with: ["image", "inspect"])
      })
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: fixture.directory.appendingPathComponent("records").path
      ).isEmpty)
  }

  @Test func emptyRunNameRestoresNameGeneration() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let yaml = fixture.directory.appendingPathComponent("compose.yaml")
    try Data("services: {web: {image: alpine:3, network_mode: none}}".utf8).write(to: yaml)
    let arguments = ["-p", "demo", "--dry-run", "run", "-dT", "--pull=never", "--name=explicit"]
    let named = try fixture.invoke(arguments + ["web"])
    #expect(named.status == 0 && named.error.contains("container start explicit"))

    let generated = try fixture.invoke(arguments + ["--name=", "web"])
    #expect(generated.status == 0, Comment(rawValue: generated.error))
    #expect(generated.error.contains("container start demo-web-run-"))
    #expect(!generated.error.contains("container start explicit"))
  }

  @Test func dryRunPlansProjectChangesWithoutChangingInventoryOrExportOutput() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("round6-dry-web-1", project: "round6-dry", service: "web")
    try fixture.record(
      "round6-dry-web-2", project: "round6-dry", service: "web", index: 2,
      state: "stopped")
    try fixture.record("round6-dry-other-1", project: "fixture-other", service: "web")
    let project = ["-p", "round6-dry"]
    let before = try fixture.invoke(project + ["ps", "-a", "--format", "json"])
    try #require(before.status == 0, Comment(rawValue: before.error))
    let archive = fixture.directory.appendingPathComponent("archive.tar")
    let bytes = Data("fixture-export".utf8)
    try bytes.write(to: archive)
    for (command, expected) in [
      (["start", "web"], "container start round6-dry-web-2"),
      (["stop", "web"], "container stop round6-dry-web-1"),
      (["restart", "web"], "container start round6-dry-web-1"),
      (["kill", "web"], "container kill round6-dry-web-1"),
      (["rm", "-s", "web"], "container delete round6-dry-web-1"),
      (["down", "--remove-orphans"], "container delete round6-dry-web-1"),
      (["export", "--output", archive.path, "web"], "container export"),
    ] {
      let preview = try fixture.invoke(project + ["--dry-run"] + command)
      #expect(preview.status == 0, Comment(rawValue: preview.error))
      #expect(preview.error.contains("[dry-run] \(expected)"))
      #expect(!preview.error.contains("round6-dry-other-1"))
      #expect(preview.calls.allSatisfy { $0.starts(with: ["network", "list"]) })
    }
    #expect(try fixture.invoke(project + ["ps", "-a", "--format", "json"]).output == before.output)
    #expect(try Data(contentsOf: archive) == bytes)
  }

  @Test(arguments: [Int32(0), 42])
  func waitDownProjectWaitsForAllTargetsAndReturnsLastExit(_ lastExit: Int32) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let definition = "name: demo\nservices: {task: {image: alpine:3}, keep: {image: alpine:3}}"
    try Data(definition.utf8).write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    try fixture.record("demo-task-1", service: "task", state: "stopping", started: true)
    try fixture.record("demo-keep-run", service: "keep", oneOff: true)
    try fixture.record(
      "demo-task-old", service: "task", state: "stopped", oneOff: true, exitCode: 45)
    try fixture.record("demo-orphan-1", service: "orphan")
    try fixture.record("demo-task-manual", service: "task", owned: false)
    try fixture.record("other-task-1", project: "other", service: "task")
    for step in ["1", "2"] {
      try FileManager.default.createDirectory(
        at: fixture.directory.appendingPathComponent("wait-transitions/\(step)"),
        withIntermediateDirectories: true)
    }
    try fixture.record(
      "demo-task-1", service: "task", state: "stopped", started: true,
      exitCode: 37, destination: "wait-transitions/1/demo-task-1.json")
    try fixture.record(
      "demo-keep-run", service: "keep", state: "stopped", oneOff: true,
      exitCode: Int(lastExit), destination: "wait-transitions/2/demo-keep-run.json")

    let result = try fixture.invoke(["wait", "--down-project", "task", "keep"])
    #expect(result.status == lastExit, Comment(rawValue: result.error))
    #expect(
      result.output.split(separator: "\n") == [
        "container \"demo-task-1\" exited with status code 37",
        "container \"demo-keep-run\" exited with status code \(lastExit)",
      ])
    #expect(
      result.calls.filter { $0.first == "stop" }.compactMap(\.last) == ["demo-orphan-1"])
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: fixture.directory.appendingPathComponent("records").path
      ).sorted() == ["demo-task-manual.json", "other-task-1.json"])
  }

  @Test(arguments: ["running", "stopped"], [false, true])
  func waitDoesNotFollowAReplacementWithTheSameName(_ state: String, _ recreated: Bool) throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    let definition = "name: demo\nservices: {task: {image: alpine:3}}"
    try Data(definition.utf8).write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    try fixture.record("demo-task-1", service: "task", started: true)
    for step in ["1", "2"] {
      try FileManager.default.createDirectory(
        at: fixture.directory.appendingPathComponent("wait-transitions/\(step)"),
        withIntermediateDirectories: true)
      let replacement = step == "1" ? state : "stopped"
      try fixture.record(
        "demo-task-1", service: "task", state: replacement, started: true,
        exitCode: replacement == "stopped" ? 59 : nil,
        destination: "wait-transitions/\(step)/demo-task-1.json",
        createdAt: recreated ? "2026-01-01T00:00:10Z" : "2025-12-31T23:59:59Z",
        startedAt: "2026-01-01T00:00:11Z")
    }

    let result = try fixture.invoke(["wait", "task"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "container \"demo-task-1\" stopped\n")
    #expect(result.error.contains("does not report container exit codes"))
    #expect(result.calls.isEmpty)
  }

  @Test func waitFallsBackToStoppedOwnedOneOffAndExcludesHelpers() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record(
      "demo-task-run", service: "task", state: "stopped", oneOff: true, exitCode: 37)
    try fixture.record(
      "demo-task-manual", service: "task", state: "stopped", owned: false, exitCode: 99)
    try fixture.record(
      "demo-task-init", service: "task", state: "stopped", oneOff: true, exitCode: 98,
      labels: ["com.docker.compose.hook": "pre_start"])
    try fixture.record(
      "demo-task-relay", service: "task", state: "stopped", exitCode: 97,
      labels: [Label.relay: "relay-hash"])
    try fixture.record("demo-keep-1", service: "keep")
    try fixture.record("other-task-1", project: "other", service: "task")

    let result = try fixture.invoke(["-p", "demo", "wait", "task"])
    #expect(result.status == 37, Comment(rawValue: result.error))
    #expect(result.output == "container \"demo-task-run\" exited with status code 37\n")
    #expect(result.calls.isEmpty)
  }

  @Test func waitDownProjectWithNoOwnedTargetKeepsProjectRunning() throws {
    let fixture = try OperationsFixture()
    defer { fixture.remove() }
    try fixture.record("demo-task-manual", service: "task", state: "stopped", owned: false)
    try fixture.record("demo-keep-1", service: "keep")

    let result = try fixture.invoke(["-p", "demo", "wait", "--down-project", "task"])
    #expect(result.status == 1 && result.output.isEmpty)
    #expect(result.error.contains("no containers for project \"demo\""))
    #expect(result.calls.isEmpty)
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("records/demo-keep-1.json").path))
  }
}

struct ServiceSelectionCLITests {
  @Test func explicitlySelectedDependenciesEnableProfilesAcrossCommands() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {image: example.invalid/app, depends_on: [db]}
          db: {image: example.invalid/db, profiles: [data]}
          other: {image: example.invalid/other, profiles: [data], depends_on: [absent]}
        """)
    defer { fixture.remove() }
    let config = try fixture.invoke(["config", "--format=json", "app", "db"])
    #expect(try config.keys("services") == ["app", "db"])
    for args in [["up", "-d"], ["create"], ["pull", "--include-deps"]] {
      let command = ["--dry-run"] + args
      let missing = try fixture.invoke(command + ["app"])
      #expect(missing.status == 1 && missing.error.contains("db"))
      let selected = try fixture.invoke(command + ["app", "db"])
      #expect(selected.status == 0, Comment(rawValue: selected.error))
      #expect(selected.error.contains("db") && selected.error.contains("app"))
      #expect(!selected.error.contains("other"))
      let all = try fixture.invoke(["--profile", "data"] + command + ["app"])
      #expect(all.status == 1 && all.error.contains("absent"))
    }
  }

  @Test func checksContainerNamesOnlyForRenderedOrCreatedServices() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {image: example.invalid/app, container_name: fixed, depends_on: [db]}
          db: {image: example.invalid/db, container_name: fixed}
          other: {image: example.invalid/other}
        """)
    defer { fixture.remove() }
    let config = ["config", "--format=json"]
    for targets in [[], ["app"], ["db", "app"]] {
      let result = try fixture.invoke(config + targets)
      #expect(result.status == 1 && result.error.contains("fixed"))
    }
    let unchecked = try fixture.invoke(config + ["--no-consistency", "app"])
    #expect(try unchecked.keys("services") == ["app", "db"])
    for target in ["db", "other"] {
      let result = try fixture.invoke(config + [target])
      #expect(try result.keys("services") == [target])
    }
    let listing = try fixture.invoke(["config", "--services"])
    #expect(listing.output.split(separator: "\n").sorted() == ["app", "db", "other"])
    let images = try fixture.invoke(["config", "--images", "app"])
    #expect(
      images.output.split(separator: "\n").sorted() == [
        "example.invalid/app", "example.invalid/db",
      ])
    let up = ["--dry-run", "up", "-d", "app"]
    let conflict = try fixture.invoke(up)
    #expect(conflict.status == 1 && conflict.error.contains("fixed"))
    let single = try fixture.invoke(up + ["--no-deps"])
    #expect(single.status == 0 && single.error.contains("container create fixed"))
  }

  @Test func implicitActivationDoesNotFollowAnUnselectedServicesOptionalDependencies() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          web:
            image: example.invalid/web
            depends_on:
              broken: {condition: service_started, required: false}
          broken: {image: example.invalid/broken, profiles: [dev], volumes: [missing:/data]}
          tool: {image: example.invalid/tool, profiles: [dev]}
        """)
    defer { fixture.remove() }
    let config = ["config", "--format=json", "tool"]
    let tool = try fixture.invoke(config)
    #expect(try tool.keys("services") == ["tool"])
    for args in [["--profile", "dev"] + config, config + ["web"], config + ["broken"]] {
      let result = try fixture.invoke(args)
      #expect(result.status == 1 && result.error.contains("missing"))
    }
  }

  @Test func implicitActivationChecksOnlyRequiredEdgesOutsideTheSelection() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          web: {image: example.invalid/web, depends_on: [helper]}
          helper:
            image: example.invalid/helper
            profiles: [dev]
            depends_on:
              optional: {condition: service_started, required: false}
          optional: {image: example.invalid/optional, profiles: [dev], volumes: [missing:/data]}
          tool: {image: example.invalid/tool, profiles: [dev]}
        """)
    defer { fixture.remove() }

    let config = ["config", "--format=json", "tool"]
    #expect(try fixture.invoke(config).keys("services") == ["tool"])
    let create = ["--dry-run", "create", "tool"]
    let plan = try fixture.invoke(create)
    #expect(plan.status == 0, Comment(rawValue: plan.error))
    #expect(plan.error.contains("container create \(fixture.name)-tool-1"))
    for args in [config + ["web"], config + ["helper"], create + ["web"], create + ["helper"]] {
      let result = try fixture.invoke(args)
      #expect(result.status == 1 && result.error.contains("undefined volume missing"))
    }
  }

  @Test(arguments: ["start", "restart"])
  func existingStartCommandsPermitAnEmptyProfileSelection(_ command: String) throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app:
            image: example.invalid/app
            profiles: [dev]
            network_mode: none
        """)
    defer { fixture.remove() }
    let container = "\(fixture.name)-app-1"
    try fixture.operations.record(
      container, project: fixture.name, service: "app", state: "stopped")

    let idle = try fixture.invoke([command])
    #expect(idle.status == 0 && idle.output.isEmpty && idle.error.isEmpty)
    #expect(idle.calls.isEmpty)

    let inactive = try fixture.invoke(["--dry-run", command])
    #expect(inactive.status == 0 && inactive.output.isEmpty && inactive.error.isEmpty)
    #expect(inactive.calls.isEmpty)

    for arguments in [[command, "app"], ["--profile=dev", command]] {
      let selected = try fixture.invoke(["--dry-run"] + arguments)
      #expect(selected.status == 0 && selected.error.contains("container start \(container)"))
      #expect(selected.calls.isEmpty)
    }

    let absent = try fixture.invoke(["--dry-run", command, "absent"])
    #expect(absent.status == 1 && absent.error.contains("no such service: absent"))
    #expect(absent.calls.isEmpty)
  }

  @Test func existingContainerCommandsScopeImplicitProfiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          db: {image: example.invalid/db}
          tool: {image: example.invalid/tool, profiles: [tools], depends_on: [db]}
          broken: {image: example.invalid/broken, profiles: [tools], depends_on: [absent]}
        jobs:
          backup:
            image: example.invalid/backup
            profiles: [tools]
            triggers: {manual: true}
            depends_on: [absent]
        """)
    defer { fixture.remove() }
    let tool = "\(fixture.name)-tool-1"
    for service in ["db", "tool", "broken"] {
      try fixture.operations.record(
        "\(fixture.name)-\(service)-1", project: fixture.name, service: service, started: true,
        digest: "sha256:fake")
    }
    try fixture.operations.record("other-tool-1", project: "other", service: "tool", started: true)
    for (arguments, action) in [
      (["stop"], "container stop"),
      (["down"], "container delete"),
      (["rm", "--stop", "--force"], "container delete"),
      (["kill"], "container kill"),
      (["pause"], "pause"),
      (["unpause"], "unpause"),
    ] {
      if arguments == ["unpause"] {
        let paused = try fixture.operations.invoke(["-p", fixture.name, "pause", "tool"])
        try #require(paused.status == 0, Comment(rawValue: paused.error))
      }
      let preview = try fixture.invoke(["--dry-run"] + arguments + ["tool"])
      #expect(preview.status == 0, Comment(rawValue: preview.error))
      #expect(preview.error.contains("[dry-run] \(action) \(tool)"))
      for unrelated in ["\(fixture.name)-db-1", "\(fixture.name)-broken-1", "other-tool-1"] {
        #expect(!preview.error.contains(unrelated))
      }
    }

    let ordered = try fixture.invoke(["--dry-run", "--parallel", "1", "stop", "db", "tool"])
    let stopped = ordered.error.split(separator: "\n").filter { $0.contains("container stop") }
    #expect(ordered.status == 0, Comment(rawValue: ordered.error))
    #expect(
      stopped.compactMap { $0.split(separator: " ").last.map(String.init) } == [
        tool, "\(fixture.name)-db-1",
      ])
    for (flags, profiles) in [(["--profile", "tools"], ""), ([], "tools")] {
      let configured = try fixture.invoke(
        flags + ["--dry-run", "stop", "tool"], profiles: profiles)
      #expect(configured.status == 1 && configured.error.contains("undefined"))
      #expect(configured.calls.isEmpty)
    }
  }

  @Test func targetedStopChecksConfiguredDependenciesBeforeActivatingProfiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          web: {image: example.invalid/web, depends_on: [tool]}
          tool: {image: example.invalid/tool, profiles: [tools]}
        """)
    defer { fixture.remove() }
    try fixture.operations.record(
      "\(fixture.name)-tool-1", project: fixture.name, service: "tool")
    let preview = try fixture.invoke(["--dry-run", "stop", "tool"])
    #expect(preview.status == 1 && preview.error.contains("web depends on disabled service tool"))
    #expect(preview.calls.isEmpty)
  }

  @Test func targetedStopRejectsInvalidDependenciesInTheSelection() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          tool: {image: example.invalid/tool, profiles: [tools], depends_on: [absent]}
        """)
    defer { fixture.remove() }
    let preview = try fixture.invoke(["--dry-run", "stop", "tool"])
    #expect(preview.status == 1 && preview.error.contains("undefined service absent"))
    #expect(preview.calls.isEmpty)
  }

  @Test func validatesServiceDependenciesOnJobsOnlyInActiveProfiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          active: {image: example.invalid/active}
          broken: {image: example.invalid/broken, profiles: [dev], depends_on: [backup]}
        jobs:
          backup: {image: example.invalid/backup, triggers: {manual: true}}
        """)
    defer { fixture.remove() }
    let config = ["config", "--format=json"]
    #expect(try fixture.invoke(config).keys("services") == ["active"])
    #expect(try fixture.invoke(config + ["active"]).keys("services") == ["active"])
    for args in [["--profile", "dev"] + config, config + ["broken"]] {
      let result = try fixture.invoke(args)
      #expect(result.status == 1 && result.error.contains("backup"))
    }
  }

  @Test func disabledJobsKeepRunOnlyDiagnosticForExistingContainerCommands() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {image: example.invalid/app}
        jobs:
          backup: {image: example.invalid/backup, profiles: [maintenance], triggers: {manual: true}}
        """)
    defer { fixture.remove() }
    for command in ["down", "stop", "rm", "kill", "pause", "unpause"] {
      let result = try fixture.invoke(["--dry-run", command, "backup"])
      #expect(result.status == 1)
      #expect(result.error.contains("job backup can only be triggered with container compose run"))
      #expect(result.calls.isEmpty)
    }
    let missing = try fixture.invoke(["--dry-run", "stop", "absent"])
    #expect(missing.status == 1 && missing.error.contains("no such service: absent"))
  }

  @Test func validatesJobProfileNamesLikeServiceProfiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        jobs:
          backup: {image: example.invalid/backup, profiles: [-bad], triggers: {manual: true}}
        """)
    defer { fixture.remove() }
    for args in [["config", "--quiet"], ["--dry-run", "run", "backup"]] {
      let result = try fixture.invoke(args)
      #expect(result.status == 1 && result.error.contains("job backup has invalid profile '-bad'"))
    }
  }

  @Test func uncheckedConfigVisitsEachServiceInACycleOnce() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          web: {image: example.invalid/web, depends_on: [db]}
          db: {image: example.invalid/db, depends_on: [web]}
          other: {image: example.invalid/other}
        """)
    defer { fixture.remove() }
    let checked = try fixture.invoke(["config", "web"])
    #expect(checked.status == 1 && checked.error.contains("dependency cycle"))
    let unchecked = ["config", "--no-consistency"]
    let listing = try fixture.invoke(unchecked + ["--services"])
    #expect(listing.status == 0, Comment(rawValue: listing.error))
    #expect(listing.output.split(separator: "\n").sorted() == ["db", "other", "web"])
    let images = try fixture.invoke(unchecked + ["--images", "w*"])
    #expect(
      images.output.split(separator: "\n").sorted() == [
        "example.invalid/db", "example.invalid/web",
      ])
    let selected = try fixture.invoke(unchecked + ["--format=json", "web"])
    #expect(try selected.keys("services") == ["db", "web"])
    let services = try Value.parseJSON(selected.output)["services"]
    #expect(services["db"]["depends_on"]["web"]["required"] == true)
    #expect(services["web"]["depends_on"]["db"]["required"] == true)
  }

  @Test func uncheckedConfigStillRequiresDependenciesForSelection() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {image: example.invalid/app, depends_on: [missing]}
          ok: {image: example.invalid/ok}
        """)
    defer { fixture.remove() }
    let config = ["config", "--no-consistency", "--format=json"]
    #expect(try fixture.invoke(config).keys("services") == ["app", "ok"])
    #expect(try fixture.invoke(config + ["ok"]).keys("services") == ["ok"])
    let missing = try fixture.invoke(config + ["app"])
    #expect(missing.status == 1 && missing.error.contains("missing"))
  }

  @Test func configExpandsPatternsAndRetainsDependencies() throws {
    let fixture = try SelectionFixture()
    defer { fixture.remove() }
    let flags = ["--profile=dev", "config", "--format=json"]
    for (selectors, expected) in [
      (["b*", "bet?", "alpha"], ["alpha", "beta", "bravo"]),
      (["b[e-r]*"], ["alpha", "beta", "bravo"]),
      (["b[^e]*"], ["bravo"]),
      (["b[!e]*"], ["alpha", "beta"]),
      ([#"b\eta"#], ["alpha", "beta"]),
    ] {
      let result = try fixture.invoke(flags + selectors)
      #expect(try result.keys("services") == expected)
    }
    for selector in ["never*", "beta[", "b[-e]*", "b[e-]*", "beta\\"] {
      let result = try fixture.invoke(flags + ["beta", selector])
      #expect(result.status != 0)
      #expect(result.error.contains("no such service: \(selector)"))
    }
  }

  @Test func resolvesProfilesBeforeMatching() throws {
    let fixture = try SelectionFixture()
    defer { fixture.remove() }
    let config = ["config", "--format=json"]
    #expect(try fixture.invoke(config + ["g*"], profiles: "qa").keys("services") == ["gamma"])

    let dev = ["--profile=dev"] + config
    let excluded = try fixture.invoke(dev + ["g*"], profiles: "qa")
    #expect(excluded.status != 0 && excluded.error.contains("no such service: g*"))
    #expect(
      try fixture.invoke(["--profile=*"] + config + ["g*"], profiles: "dev").keys("services")
        == ["gamma"])

    let inactive = try fixture.invoke(config + ["b*"], profiles: "qa")
    #expect(inactive.status != 0 && inactive.error.contains("no such service: b*"))
    #expect(
      try fixture.invoke(config + ["b*", "beta"], profiles: "qa").keys("services")
        == ["alpha", "beta", "bravo"])
    #expect(
      try fixture.invoke(config + ["*"], profiles: "\nqa,\ndev\n").keys("services")
        == ["alpha", "beta", "bravo", "delta", "gamma"])
  }

  @Test func selectedBuildAndWatchSkipInvalidSiblingsInImplicitlyEnabledProfiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app:
            image: example.invalid/app
            build: {dockerfile_inline: FROM scratch}
            profiles: [dev]
            develop: {watch: [{action: restart, path: compose.yaml}]}
          invalid: {image: example.invalid/invalid, profiles: [dev], depends_on: [missing]}
        """)
    defer { fixture.remove() }

    #expect(try fixture.invoke(["build", "--print", "app"]).keys("target") == ["app"])
    let watch = ["--dry-run", "watch", "--no-up", "app"]
    let selected = try fixture.invoke(watch)
    #expect(selected.status == 0, Comment(rawValue: selected.error))
    #expect(selected.error.contains("[dry-run] watch app:"))

    for arguments in [["build", "--print", "app"], watch] {
      let explicitProfile = try fixture.invoke(["--profile=dev"] + arguments)
      #expect(explicitProfile.status != 0)
      #expect(explicitProfile.error.contains("depends on undefined service missing"))
    }
  }

  @Test func selectedOperationsSkipInvalidSiblingsInImplicitlyEnabledProfiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app:
            image: example.invalid/app
            build: {dockerfile_inline: FROM scratch}
            profiles: [dev]
            depends_on: [db]
          db: {image: example.invalid/db}
          invalid: {image: example.invalid/invalid, profiles: [dev], depends_on: [missing]}
        """)
    defer { fixture.remove() }
    try fixture.storeImages(["example.invalid/app:latest"])

    for (arguments, operation) in [
      (["up", "--detach", "app"], "container create \(fixture.name)-app-1"),
      (["create", "app"], "container create \(fixture.name)-app-1"),
      (["scale", "app=1"], "container create \(fixture.name)-app-1"),
      (["run", "--detach", "--name", "one-off", "app"], "container create one-off"),
      (["pull", "app"], "container image pull example.invalid/app"),
      (["push", "app"], "container image push example.invalid/app"),
    ] {
      let selected = try fixture.invoke(["--dry-run"] + arguments)
      #expect(selected.status == 0, Comment(rawValue: selected.error))
      #expect(selected.error.contains(operation))
      let explicitProfile = try fixture.invoke(["--profile=dev", "--dry-run"] + arguments)
      #expect(explicitProfile.status != 0)
      #expect(explicitProfile.error.contains("depends on undefined service missing"))
    }
  }

  @Test func pushChecksFilesOnlyInTheSelectedDependencyGraph() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {image: example.invalid/app, build: ., depends_on: [db]}
          db: {image: example.invalid/db, build: ., env_file: db.env}
          other: {image: example.invalid/other, env_file: missing.env, label_file: missing.labels}
        """)
    defer { fixture.remove() }
    try fixture.storeImages(["example.invalid/app:latest", "example.invalid/db:latest"])
    let flags = ["--dry-run", "push"]
    let missing = try fixture.invoke(flags + ["app"])
    #expect(missing.status != 0 && missing.error.contains("db.env"))
    let file = fixture.operations.directory.appendingPathComponent("db.env")
    try Data("DATABASE=demo\n".utf8).write(to: file)
    let single = try fixture.invoke(flags + ["a*"])
    #expect(single.status == 0 && single.error.contains("container image push example.invalid/app"))
    #expect(!single.error.contains("example.invalid/db"))
    let dependencies = try fixture.invoke(flags + ["--include-deps", "app"])
    #expect(
      dependencies.status == 0
        && dependencies.error.contains("container image push example.invalid/db"))
    #expect(!dependencies.error.contains("example.invalid/other"))
    #expect(try fixture.invoke(flags).status != 0)
  }

  @Test func buildReadsLabelFilesOnlyForInitiallyEnabledServices() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {build: {dockerfile_inline: FROM scratch}, profiles: [dev]}
          sibling: {image: example.invalid/sibling, profiles: [dev], label_file: missing.labels}
        """)
    defer { fixture.remove() }

    #expect(try fixture.invoke(["build", "--print", "app"]).keys("target") == ["app"])
    let explicitProfile = try fixture.invoke(["--profile=dev", "build", "--print", "app"])
    #expect(explicitProfile.status != 0)
    #expect(explicitProfile.error.contains("label file"))
    #expect(explicitProfile.error.contains("missing.labels"))
  }

  @Test func pullReadsOnlySelectedServicesAndDependenciesLabelFiles() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app: {image: example.invalid/app, depends_on: [db]}
          db: {image: example.invalid/db, env_file: missing.env, label_file: db.labels}
          sibling: {image: example.invalid/sibling, label_file: missing.labels}
        """)
    defer { fixture.remove() }
    let labels = fixture.operations.directory.appendingPathComponent("db.labels")
    try Data("role=db\n".utf8).write(to: labels)

    let pull = ["--dry-run", "pull"]
    let app = try fixture.invoke(pull + ["a*"])
    #expect(app.status == 0, Comment(rawValue: app.error))
    #expect(app.error.contains("container image pull example.invalid/app"))
    #expect(!app.error.contains("container image pull example.invalid/db"))
    let dependencies = try fixture.invoke(pull + ["--include-deps", "app"])
    #expect(dependencies.status == 0, Comment(rawValue: dependencies.error))
    #expect(dependencies.error.contains("container image pull example.invalid/db"))

    for target in [[], ["sibling"]] {
      let selected = try fixture.invoke(pull + target)
      #expect(selected.status != 0)
      #expect(selected.error.contains("label file") && selected.error.contains("missing.labels"))
    }
    try FileManager.default.removeItem(at: labels)
    for flags in [[], ["--include-deps"]] {
      let dependency = try fixture.invoke(pull + flags + ["app"])
      #expect(dependency.status != 0)
      #expect(dependency.error.contains("label file") && dependency.error.contains("db.labels"))
    }
  }

  @Test func literalBuildTargetEnablesBuildContextProfilesBeforeMatchingPatterns() throws {
    let fixture = try SelectionFixture(
      definition: """
        services:
          app:
            build:
              dockerfile_inline: FROM toolchain
              additional_contexts: {toolchain: "service:base"}
          base: {profiles: [bootstrap], build: {dockerfile_inline: FROM scratch}}
          base-extra: {profiles: [bootstrap], build: {dockerfile_inline: FROM scratch}}
          unrelated: {profiles: [bootstrap], image: example.invalid/unrelated, depends_on: [missing]}
        """)
    defer { fixture.remove() }
    let build = ["build", "--print"]
    let inactive = try fixture.invoke(build + ["base*"])
    #expect(inactive.status != 0)
    #expect(inactive.error.contains("no such service: base*"))
    #expect(try fixture.invoke(build + ["app"]).keys("target") == ["app", "base"])
    #expect(
      try fixture.invoke(build + ["app", "base*"]).keys("target") == ["app", "base", "base-extra"])
  }

  @Test func preservesListingSemantics() throws {
    let fixture = try SelectionFixture()
    defer { fixture.remove() }
    let config = ["--profile=dev", "config"]
    let services = try fixture.invoke(config + ["--services", "never*"])
    #expect(services.status == 0)
    #expect(services.output.split(separator: "\n").sorted() == ["alpha", "beta", "bravo", "delta"])
    let networks = try fixture.invoke(config + ["--networks", "never*"])
    #expect(networks.status == 0)
    #expect(networks.output.split(separator: "\n").sorted() == ["back", "default", "front"])
    let images = try fixture.invoke(config + ["--images", "bet?"])
    #expect(images.status == 0)
    #expect(
      images.output.split(separator: "\n").sorted() == [
        "example.invalid/alpha", "example.invalid/beta",
      ])

    let hash = try fixture.invoke(config + ["--hash", "b*", "never*"])
    #expect(hash.status == 0, Comment(rawValue: hash.error))
    #expect(
      hash.output.split(separator: "\n").compactMap { $0.split(separator: " ").first }
        == ["beta", "bravo"])
    let disabledHash = try fixture.invoke(["config", "--hash", "beta"])
    #expect(disabledHash.status != 0 && disabledHash.error.contains("no such service: beta"))
  }

  @Test func forwardsImageAndLifecycleTargets() throws {
    let fixture = try SelectionFixture()
    defer { fixture.remove() }
    let dev = ["--profile=dev"]
    let build = try fixture.invoke(dev + ["build", "--print", "bet?"])
    #expect(try build.keys("target") == ["alpha", "beta"])

    let up = dev + ["--dry-run", "up", "--detach"]
    let withDependencies = try fixture.invoke(up + ["bet?"])
    #expect(withDependencies.status == 0, Comment(rawValue: withDependencies.error))
    #expect(withDependencies.error.contains("container create \(fixture.name)-alpha-1"))
    #expect(withDependencies.error.contains("container create \(fixture.name)-beta-1"))
    #expect(!withDependencies.error.contains("container create \(fixture.name)-bravo-1"))

    let noDependencies = try fixture.invoke(up + ["--no-deps", "b*"])
    #expect(noDependencies.status == 0, Comment(rawValue: noDependencies.error))
    #expect(!noDependencies.error.contains("container create \(fixture.name)-alpha-1"))
    #expect(noDependencies.error.contains("container create \(fixture.name)-beta-1"))
    #expect(noDependencies.error.contains("container create \(fixture.name)-bravo-1"))

    let watch = try fixture.invoke(dev + ["--dry-run", "watch", "--no-up", "bet?"])
    #expect(watch.status == 0, Comment(rawValue: watch.error))
    #expect(watch.error.contains("[dry-run] watch alpha:"))
  }

  @Test func preservesExactNamesAndGuestArguments() throws {
    let fixture = try SelectionFixture()
    defer { fixture.remove() }
    let dry = ["--profile=dev", "--dry-run"]
    for arguments in [
      ["run", "--detach", "bet?", "echo", "b*"],
      ["scale", "bet?=0"],
    ] {
      let result = try fixture.invoke(dry + arguments)
      #expect(result.status != 0)
      #expect(result.error.contains("no such service: bet?"))
    }

    let missing = try fixture.invoke(dry + ["exec", "bet?", "echo", "b*"])
    #expect(missing.status != 0)
    #expect(
      missing.error.contains(#"service "bet?" is not running"#), Comment(rawValue: missing.error))
    #expect(!missing.calls.contains { $0.first == "exec" })

    let run = try fixture.invoke(
      dry + ["run", "--detach", "--no-deps", "beta", "echo", "b*", "[abc]", "--help"])
    #expect(run.status == 0, Comment(rawValue: run.error))
    #expect(run.error.contains("container start \(fixture.name)-beta-run-"))

    try fixture.operations.record("fixture-beta", project: fixture.name, service: "beta")
    let exec = try fixture.invoke([
      "--profile=dev", "exec", "-T", "beta", "echo", "b*", "[abc]", "--help",
    ])
    #expect(exec.status == 42)
    #expect(exec.calls.first?.suffix(5) == ["fixture-beta", "echo", "b*", "[abc]", "--help"])
  }
}

private struct SelectionFixture {
  struct Result {
    let status: Int32
    let output: String
    let error: String
    let calls: [[String]]

    func keys(_ key: String) throws -> [String] {
      try #require(status == 0, Comment(rawValue: error))
      let root = try #require(
        JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
      return try #require(root[key] as? [String: Any]).keys.sorted()
    }
  }

  let operations: OperationsFixture
  let name = "cc12-patterns-" + UUID().uuidString.prefix(12).lowercased()

  init(
    definition: String = """
    services:
      alpha:
        image: example.invalid/alpha
        build: .
        networks: [front]
        develop:
          watch:
            - {action: restart, path: compose.yaml}
      beta:
        image: example.invalid/beta
        build: .
        profiles: [dev]
        depends_on: [alpha]
      bravo:
        image: example.invalid/bravo
        profiles: [dev]
      gamma:
        image: example.invalid/gamma
        profiles: [qa]
      delta:
        image: example.invalid/delta
        networks: [back]
    networks:
      front: {}
      back: {}
    """
  ) throws {
    operations = try OperationsFixture()
    try definition.write(
      to: operations.directory.appendingPathComponent("compose.yaml"), atomically: true,
      encoding: .utf8)
  }

  func storeImages(_ names: [String]) throws {
    let images: [Value] = names.map {
      [
        "configuration": ["name": .string($0), "descriptor": ["digest": "sha256:fixture"]],
        "variants": [],
      ]
    }
    let file = operations.directory.appendingPathComponent("images.json")
    try Value.array(images).json().write(to: file, atomically: true, encoding: .utf8)
  }

  func remove() { operations.remove() }

  func invoke(_ arguments: [String], profiles: String = "") throws -> Result {
    try "COMPOSE_PROFILES='\(profiles)'\n".write(
      to: operations.directory.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    let result = try operations.invoke(
      ["--project-name", name, "--file", "compose.yaml"] + arguments)
    return Result(
      status: result.status, output: result.output, error: result.error, calls: result.calls)
  }
}

private struct OperationsFixture {
  let directory: URL
  private let executable: URL

  init() throws {
    let files = FileManager.default
    executable = try composeExecutable()
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    for folder in ["records", "calls"] {
      try files.createDirectory(
        at: directory.appendingPathComponent(folder),
        withIntermediateDirectories: true)
    }
    let wrapper = directory.appendingPathComponent("container")
    try Data(Self.stub.utf8).write(to: wrapper)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func record(
    _ id: String, project: String = "demo", service: String?, index: Int? = 1,
    state: String = "running", started: Bool = false, oneOff: Bool = false, owned: Bool = true,
    configFiles: String? = nil, ports: [Value] = [], exitCode: Int? = nil,
    destination: String? = nil, environment: [String] = [], labels extraLabels: Object = [:],
    mounts: [Value] = [], image: String = "alpine:3", digest: String? = nil,
    executable: String? = nil, arguments: [String] = [], platform: Value = .null,
    createdAt: String = "2025-12-31T23:59:59Z", startedAt: String = "2026-01-01T00:00:00Z",
    terminal: Bool? = nil
  ) throws {
    var labels: Object = [
      Label.project: .string(project), Label.oneOff: .string(oneOff ? "True" : "False"),
    ]
    if let service { labels[Label.service] = .string(service) }
    if let index { labels[Label.number] = .string(String(index)) }
    labels.merge(extraLabels) { _, extra in extra }
    if owned { labels[Label.hash] = "fixture-hash" }
    if let configFiles { labels[Label.configFiles] = .string(configFiles) }
    var status: Value = ["state": .string(state)]
    if started { status["startedDate"] = .string(startedAt) }
    if let exitCode { status["exitCode"] = .int(exitCode) }
    var reference: Value = ["reference": .string(image)]
    if let digest { reference["descriptor"] = ["digest": .string(digest)] }
    var record: Value = [
      "id": .string(id), "status": status,
      "configuration": [
        "creationDate": .string(createdAt),
        "image": reference, "labels": .object(labels),
        "publishedPorts": .array(ports), "mounts": .array(mounts), "platform": platform,
        "initProcess": [
          "executable": executable.map(Value.string) ?? .null,
          "environment": .array(environment.map(Value.string)),
          "arguments": .array(arguments.map(Value.string)),
        ],
      ],
    ]
    if let terminal { record["configuration"]["initProcess"]["terminal"] = .bool(terminal) }
    try Data(record.json().utf8).write(
      to: directory.appendingPathComponent(destination ?? "records/\(id).json"))
  }

  func volume(_ id: String, labels: [String: String]) throws {
    var labels = labels
    labels[Label.project] = "demo"
    let record: Value = [
      "id": .string(id),
      "configuration": [
        "source": .string("/volumes/\(id)"), "driver": "local",
        "labels": .object(labels.mapValues(Value.string)),
      ],
    ]
    let inventory = directory.appendingPathComponent("volumes.json")
    let existing =
      try FileManager.default.fileExists(atPath: inventory.path)
      ? Value.parseJSON(String(contentsOf: inventory, encoding: .utf8)).array : []
    try Data(Value.array(existing + [record]).json().utf8).write(to: inventory)
  }

  func command(_ arguments: [String], timeZone: String = "UTC") -> Process {
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "KEY": "from environment", "TZ": timeZone,
    ]
    return child
  }

  func streamingStats(
    _ arguments: [String], terminal: Bool, through complete: (String) throws -> Bool
  ) throws -> String {
    let child = command(arguments)
    let readOutput: FileHandle
    let writeOutput: FileHandle
    if terminal {
      var master: Int32 = -1
      var slave: Int32 = -1
      try #require(openpty(&master, &slave, nil, nil, nil) == 0)
      readOutput = FileHandle(fileDescriptor: master, closeOnDealloc: true)
      writeOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    } else {
      let output = Pipe()
      readOutput = output.fileHandleForReading
      writeOutput = output.fileHandleForWriting
    }
    let diagnostic = directory.appendingPathComponent("stream-diagnostic")
    try Data().write(to: diagnostic)
    let error = try FileHandle(forWritingTo: diagnostic)
    defer { try? error.close() }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = writeOutput
    child.standardError = error
    let exited = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in exited.signal() }
    try child.run()
    defer {
      if child.isRunning {
        kill(child.processIdentifier, SIGKILL)
      }
      child.waitUntilExit()
    }
    try writeOutput.close()
    let deadline = DispatchTime.now() + .seconds(12)
    var output = ""
    var received = false
    while child.isRunning && DispatchTime.now() < deadline && !received {
      var descriptor = pollfd(fd: readOutput.fileDescriptor, events: Int16(POLLIN), revents: 0)
      guard poll(&descriptor, 1, 100) > 0, descriptor.revents & Int16(POLLIN) != 0 else {
        continue
      }
      var bytes = [UInt8](repeating: 0, count: 4096)
      let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
      guard count > 0 else { break }
      output += String(decoding: bytes.prefix(count), as: UTF8.self)
      received = try complete(output)
    }
    try #require(child.isRunning && received, Comment(rawValue: output))
    try #require(kill(child.processIdentifier, SIGTERM) == 0)
    try #require(exited.wait(timeout: .now() + .seconds(5)) == .success)
    let diagnostics = try String(contentsOf: diagnostic, encoding: .utf8)
    #expect(diagnostics.isEmpty, Comment(rawValue: diagnostics))
    return output
  }

  func invoke(_ arguments: [String], timeZone: String = "UTC", dockerConfig: String? = nil) throws
    -> (
      status: Int32, output: String, error: String, calls: [[String]], outputBytes: Data
    )
  {
    let files = FileManager.default
    let calls = directory.appendingPathComponent("calls")
    for file in try files.contentsOfDirectory(at: calls, includingPropertiesForKeys: nil) {
      try files.removeItem(at: file)
    }
    let diagnostic = directory.appendingPathComponent("diagnostic")
    try Data().write(to: diagnostic)
    let error = try FileHandle(forWritingTo: diagnostic)
    defer { try? error.close() }
    let child = command(arguments, timeZone: timeZone)
    child.environment?["DOCKER_CONFIG"] = dockerConfig
    let output = Pipe()
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = error
    try child.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    let transcript = try files.contentsOfDirectory(at: calls, includingPropertiesForKeys: nil).map {
      let arguments = try Data(contentsOf: $0).split(separator: 0, omittingEmptySubsequences: false)
      return arguments.dropLast().map { String(decoding: $0, as: UTF8.self) }
    }
    return (
      child.terminationStatus, String(decoding: data, as: UTF8.self),
      try String(contentsOf: diagnostic, encoding: .utf8), transcript, data
    )
  }

  private static let stub = #"""
    #!/bin/sh
    set -eu
    if [ "$1" != list ]; then printf '%s\0' "$@" > "calls/$$"; fi
    for operand do :; done
    case "$1" in
      list)
        if [ -f list-worker.pl ] && [ ! -f list-worker-started ]; then
          : > list-worker-started
          exec /usr/bin/perl list-worker.pl
        fi
        printf '['
        comma=
        for file in records/*.json; do
          [ -f "$file" ] || continue
          printf '%s' "$comma"
          cat "$file"
          comma=,
        done
        printf ']\n'
        for step in wait-transitions/* stats-transitions/*; do
          [ -d "$step" ] || continue
          for record in "$step"/*.json; do mv "$record" records/; done
          rmdir "$step"
          break
        done
        ;;
      exec)
        if [ "$operand" = fixture-pre-stop ] && [ -f pre-stop-worker.pl ]; then
          exec /usr/bin/perl pre-stop-worker.pl
        fi
        if [ -f top-applets ]; then
          case "${3-}:${4-}" in
            /tools/busybox:--list) cat top-applets ;;
            /tools/busybox:sh)
              printf '%s\n' 7 'PID PPID USER COMMAND' ' 1  0 1001 /tools/busybox tail -f /dev/null' ' 7  0 1001 /tools/busybox ps -o pid,ppid,user,args'
              ;;
            *) printf 'Error: failed to find target executable %s\n' "$3" >&2; exit 1 ;;
          esac
          exit 0
        fi
        if [ "${2-}" = --user ] && [ "${3-}" = 0 ] && [ "${10-}" = compose-pause ]; then
          exit 0
        fi
        if [ "${3-}" = /bin/sh ] && [ "${4-}" = -ec ]; then
          [ ! -f top-without-shell ] || exit 127
          printf '%s\n' 2 'PID PPID USER COMMAND' ' 1  0 root tail -f /dev/null' ' 2  0 root ps -o fixture'
          exit 0
        fi
        if [ "${3-}" = ps ]; then
          printf '%s\n' 'PID PPID USER COMMAND' ' 1  0 root tail -f /dev/null'
          exit 0
        fi
        if [ "${2-}" = --detach ]; then
          printf 'demo-web-1\n'
          exit 0
        fi
        exit 42
        ;;
      stats)
        if [ -f remove-during-stats ]; then
          rm records/demo-web-1.json remove-during-stats
          if [ -f replacement.json ]; then mv replacement.json records/demo-web-1.json; fi
        fi
        if [ -f stats-failure ]; then
          cat stats-failure >&2
          rm stats-failure
          exit 1
        fi
        printf '%s\n' '[{"id":"demo-web-1","numProcesses":5,"cpuUtilization":0.25,"memoryUsageBytes":1280,"memoryLimitBytes":2097152,"networkRxBytes":1500,"networkTxBytes":2000,"blockReadBytes":0,"blockWriteBytes":0},{"id":"demo-web-2","numProcesses":7,"cpuUtilization":0.5,"memoryUsageBytes":600},{"id":"other-app-1","numProcesses":2}]'
        ;;
      kill)
        if [ -f signal-log-ready ]; then
          printf '%s\n' "$@" > signal-proxy-request.new
          mv signal-proxy-request.new signal-proxy-request
          if [ -f reject-signal-proxy ]; then
            printf '%s\n' 'guest stopped during signal delivery' >&2
            exit 1
          fi
        fi
        ;;
      cp|export|run) ;;
      create)
        shift
        labels= sep= name=
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --name) name=$2; shift 2 ;;
            --label)
              labels="$labels$sep\"${2%%=*}\":\"${2#*=}\""
              sep=,
              shift 2
              ;;
            *) shift ;;
          esac
        done
        printf '{"id":"%s","configuration":{"image":{"descriptor":{"digest":"sha256:fake"}},"labels":{%s}},"status":{"state":"stopped"}}\n' \
          "$name" "$labels" > "records/$name.json"
        ;;
      logs)
        if [ -f log-worker.pl ]; then exec /usr/bin/perl log-worker.pl; fi
        if [ -f "no-native-log-$operand" ]; then exit 0; fi
        printf 'output for %s' "$operand"
        if [ -f "remove-after-log-$operand" ]; then
          rm "records/$operand.json"
        fi
        if [ -f stopped-on-follow ]; then
          mv stopped-on-follow "records/$operand.json"
          exec /usr/bin/perl -e 'alarm 5; exec @ARGV' tail -n 0 -f "records/$operand.json"
        fi
        ;;
      stop)
        sed 's/"state":"running"/"state":"stopped"/' "records/$operand.json" > updated
        mv updated "records/$operand.json"
        ;;
      delete) rm "records/$operand.json" ;;
      volume)
        if [ -f volumes.json ]; then cat volumes.json; else printf '[]\n'; fi
        ;;
      image)
        if [ -f images.json ]; then cat images.json
        else printf '%s\n' '[{"configuration":{"descriptor":{"digest":"sha256:fake"}},"variants":[]}]'; fi
        ;;
      network) printf '[]\n' ;;
      *) exit 64 ;;
    esac
    """#
}
