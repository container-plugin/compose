import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct RuntimeSettingsCLITests {
  @Test(arguments: [
    "start_interval: 2s", "start_interval: 0s", "interval: 500us", "timeout: 1ns",
    "start_period: 999us",
    "start_interval: 10us, start_period: 1s",
  ])
  func validatesHealthcheckTimingAtLaunchOnly(_ timing: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("healthcheck: {test: [CMD, 'true'], \(timing)}")
    let config = try fixture.invoke(["config", "--quiet"])
    #expect(config.status == 0, Comment(rawValue: config.error))
    let launch = try fixture.invoke(["--dry-run", "up", "-d"])
    #expect(launch.status == 1)
    #expect(launch.error.contains("healthcheck."))
    #expect(launch.arguments.isEmpty)
  }

  @Test(arguments: ["timeout: 1ms", "start_interval: 1ms, start_period: 0s"])
  func acceptsHealthcheckTimingBoundaries(_ timing: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("healthcheck: {test: [CMD, 'true'], \(timing)}")
    let launch = try fixture.invoke(["--dry-run", "up", "-d"])
    #expect(launch.status == 0, Comment(rawValue: launch.error))
    #expect(launch.error.contains("container create"))
  }

  @Test func checksTheHostnameOfTheActualOneOffContainer() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("hostname: worker")
    let run = ["run", "-d", "--rm", "-T", "--no-deps", "--name"]
    for name in ["worker", "worker.example"] {
      let launched = try fixture.invoke(["--dry-run"] + run + [name, "app", "hostname"])
      try #require(launched.status == 0, Comment(rawValue: launched.error))
      #expect(launched.error.contains("container create \(name)"))
      #expect(launched.arguments.isEmpty)
    }
    try fixture.writeService("hostname: node.dev\ndomainname: example.org\nmem_limit: 269037568")
    let customName = try fixture.invoke(["--dry-run"] + run + ["unrelated", "app", "hostname"])
    #expect(customName.status == 0, Comment(rawValue: customName.error))
    #expect(customName.error.contains("container create unrelated"))
    #expect(customName.arguments.isEmpty)
    try fixture.writeService("hostname: worker\nruntime: custom-handler")
    let custom = try fixture.invoke(run + ["worker", "app", "hostname"])
    #expect(custom.status == 1)
    #expect(custom.error.contains("hostname"))
    #expect(custom.arguments.isEmpty)
  }

  @Test func translatesRuntimeSettingsForRun() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(
      """
      security_opt:
        - systempaths=unconfined
        - seccomp=unconfined
        - apparmor=unconfined
        - label=disable
        - no-new-privileges=FALSE
        - no-new-privileges:0
      group_add: ["0007654", "7654"]
      cpu_period: 100000
      cpu_quota: 100000
      deploy:
        resources:
          limits: {memory: 256m, pids: -1}
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "echo", "ready"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    for (flag, value) in [
      ("--masked-path", "NONE"), ("--read-only-path", "NONE"), ("--gid", "7654"),
      ("--cpus", "1"), ("--memory", "256M"),
    ] {
      let index = try #require(result.arguments.firstIndex(of: flag))
      #expect(result.arguments[index + 1] == value)
    }
    #expect(result.arguments.suffix(3) == ["alpine:3.23", "echo", "ready"])
  }

  @Test func acceptsExplicitNativeProcessDefaults() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(
      """
      runtime: container-runtime-linux
      cgroup: private
      ipc: private
      userns_mode: host
      umask: "022"
      user: "1000:1001"
      group_add: [1001]
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let runtime = try #require(result.arguments.firstIndex(of: "--runtime"))
    let user = try #require(result.arguments.firstIndex(of: "--user"))
    #expect(result.arguments[runtime + 1] == "container-runtime-linux")
    #expect(result.arguments[user + 1] == "1000:1001")
    #expect(!result.arguments.contains("--gid"))
  }

  @Test func keepsANamedSupplementalGroupThatMatchesThePrimaryGroup() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("user: '1000:staff'\ngroup_add: [staff]")
    let command = ["run", "--rm", "-T", "--no-deps"]
    let result = try fixture.invoke(command + ["app", "true"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let user = try #require(result.arguments.firstIndex(of: "--user"))
    #expect(result.arguments[user + 1] == "1000:staff")
    #expect(!result.arguments.contains("--gid"))

    let override = try fixture.invoke(
      ["--dry-run", "run", "-d", "--no-deps", "--user", "1000:other", "app", "true"])
    #expect(override.status == 0)
    #expect(override.error.contains("container create"))
    #expect(override.arguments.isEmpty)
  }

  @Test func forwardsRuntimeHandlerNamesVerbatim() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("runtime: custom-handler")
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let runtime = try #require(result.arguments.firstIndex(of: "--runtime"))
    #expect(result.arguments[runtime + 1] == "custom-handler")
  }

  @Test(arguments: [
    ("sysctls: {net.core.somaxconn: 0}", "0"),
    ("sysctls: [net.core.somaxconn=8192]", "8192"),
    (
      "sysctls: {net.core.somaxconn: '2147483647'}\nruntime: container-runtime-linux",
      "2147483647"
    ),
  ])
  func setsTheGuestTCPListenBacklog(_ settings: String, value: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let kernelArguments = zip(result.arguments, result.arguments.dropFirst()).compactMap {
      flag, argument in
      flag == "--kernel-arg" ? argument : nil
    }
    #expect(kernelArguments == ["sysctl.net.core.somaxconn=\(value)"])
  }

  @Test func appliesGuestTCPAndUDPSettingsAsSeparateBootArguments() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(
      """
      sysctls:
        net.ipv4.udp_rmem_min: 8192
        net.ipv4.tcp_keepalive_time: '1800'
        net.core.somaxconn: 1024
        net.ipv4.tcp_notsent_lowat: 4294967295
        net.ipv4.tcp_fastopen: 3
        net.ipv4.ip_forward: 1
        net.ipv4.conf.default.rp_filter: 2
        net.ipv4.conf.all.src_valid_mark: 1
        net.ipv4.ip_default_ttl: 255
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let settings = zip(result.arguments, result.arguments.dropFirst()).compactMap {
      flag, argument in flag == "--kernel-arg" ? argument : nil
    }
    #expect(
      settings == [
        "sysctl.net.core.somaxconn=1024",
        "sysctl.net.ipv4.conf.all.src_valid_mark=1", "sysctl.net.ipv4.conf.default.rp_filter=2",
        "sysctl.net.ipv4.ip_default_ttl=255", "sysctl.net.ipv4.ip_forward=1",
        "sysctl.net.ipv4.tcp_fastopen=3", "sysctl.net.ipv4.tcp_keepalive_time=1800",
        "sysctl.net.ipv4.tcp_notsent_lowat=4294967295", "sysctl.net.ipv4.udp_rmem_min=8192",
      ])
  }

  @Test(arguments: [
    (
      """
      sysctls:
        net.ipv4.ip_local_port_range: "1\\t  65535"
        net.ipv4.ip_unprivileged_port_start: 0
        net.ipv4.tcp_sack: 0
      """,
      [
        "sysctl.net.ipv4.ip_unprivileged_port_start=0",
        #"sysctl.net.ipv4.ip_local_port_range="1 65535""#,
        "sysctl.net.ipv4.tcp_sack=0",
      ]
    ),
    (
      """
      sysctls:
        - net.ipv4.ip_unprivileged_port_start=65535
        - net.ipv4.ip_local_port_range=65535 65535
      """,
      [
        #"sysctl.net.ipv4.ip_local_port_range="65535 65535""#,
        "sysctl.net.ipv4.ip_unprivileged_port_start=65535",
      ]
    ),
    (
      "sysctls: [net.ipv4.ip_local_port_range=1024 1024]",
      [#"sysctl.net.ipv4.ip_local_port_range="1024 1024""#]
    ),
    (
      "sysctls: [net.ipv4.ip_unprivileged_port_start=32768]",
      ["sysctl.net.ipv4.ip_unprivileged_port_start=32768"]
    ),
  ])
  func appliesGuestPortSettingsInKernelOrder(_ settings: String, expected: [String]) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let kernelArguments = zip(result.arguments, result.arguments.dropFirst()).compactMap {
      flag, argument in flag == "--kernel-arg" ? argument : nil
    }
    #expect(kernelArguments == expected)
  }

  @Test(arguments: [
    (
      "sysctls: {net.core.somaxconn: 8192, net.core.netdev_max_backlog: 1024}",
      "net.core.netdev_max_backlog"
    ),
    ("sysctls: [net.core.somaxconn]", "canonical decimal integer"),
    ("sysctls: {net.core.somaxconn: '-1'}", "canonical decimal integer"),
    ("sysctls: {net.core.somaxconn: '01024'}", "canonical decimal integer"),
    ("sysctls: {net.core.somaxconn: '2147483648'}", "canonical decimal integer"),
    ("sysctls: [net.ipv4.tcp_keepalive_time=0]", "canonical decimal integer"),
    ("sysctls: [net.ipv4.tcp_keepalive_probes=128]", "canonical decimal integer"),
    ("sysctls: [net.ipv4.tcp_tw_reuse=3]", "canonical decimal integer"),
    ("sysctls: [net.ipv4.ip_default_ttl=0]", "from 1 to 255"),
    ("sysctls: [net.ipv4.conf.all.rp_filter=3]", "from 0 to 2"),
    ("sysctls: [net.ipv4.tcp_fastopen=4]", "from 0 to 3"),
    ("sysctls: [net.ipv4.tcp_low_latency=1]", "unsupported sysctls key"),
    ("sysctls: [net.ipv4.conf.default.forwarding=1]", "unsupported sysctls key"),
    ("sysctls: [net.core.rmem_default=131072]", "unsupported sysctls key"),
    ("sysctls: [net.ipv4.ip_unprivileged_port_start=65536]", "from 0 to 65535"),
    ("sysctls: [net.ipv4.ip_unprivileged_port_start=32769]", "must not exceed"),
    ("sysctls: [net.ipv4.ip_local_port_range=1023 65535]", "must not exceed"),
    (
      "sysctls: [net.ipv4.ip_unprivileged_port_start=5000, net.ipv4.ip_local_port_range=4000 6000]",
      "must not exceed"
    ),
    ("sysctls: [net.ipv4.udp_rmem_min=+2]", "canonical decimal integer"),
    (
      "sysctls: {net.core.somaxconn: '1024 sysctl.net.core.somaxconn=8192'}",
      "canonical decimal integer"
    ),
    ("sysctls: {net.core.somaxconn: 8192}\nruntime: custom-handler", "Apple Linux runtime"),
  ])
  func rejectsUnverifiedGuestSysctls(_ settings: String, diagnostic: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    #expect(result.status == 1)
    #expect(result.error.contains(diagnostic), Comment(rawValue: result.error))
    #expect(result.arguments.isEmpty)
  }

  @Test(arguments: [
    "sysctls: {kernel.shmmax: 268435456, fs.mqueue.msgsize_max: 16384}",
    "sysctls: [kernel.sem=250 32000 32 128, net.ipv4.tcp_rmem=4096 131072 6291456]",
  ])
  func acceptsNativeSysctlsInMapAndListForm(_ settings: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)
    let result = try fixture.invoke(["--dry-run", "create", "app"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error.contains("[dry-run] container create"))
  }

  @Test(arguments: [
    ("sysctls: [kernel.hostname=worker]", "unsupported sysctls key"),
    ("sysctls: [kernel.domainname=example.test]", "unsupported sysctls key"),
    ("sysctls: [vm.max_map_count=262144]", "unsupported sysctls key"),
    ("sysctls: [net.ipv4../kernel/core_pattern=oops]", "unsupported sysctls key"),
    ("sysctls: [kernel.sem=250 32000 32]", "4 canonical decimal integers"),
    ("sysctls: [kernel.shmmax=18446744073709551616]", "canonical decimal integer"),
    ("sysctls: [fs.mqueue.msgsize_max=127]", "from 128"),
    ("sysctls: [fs.mqueue.msg_max=65537]", "to 65536"),
    ("sysctls: [net.ipv4.tcp_rmem=4095 8192 16384]", "3 canonical decimal integers"),
    ("sysctls: [net.ipv4.tcp_wmem=16384 4096 8192]", "in ascending order"),
    ("sysctls: {net.ipv4.tcp_rmem: \"4096\\n131072 6291456\"}", "3 canonical decimal integers"),
    ("sysctls: [net.ipv4.tcp_congestion_control=reno;ls]", "algorithm name"),
    ("sysctls: [net.ipv6.conf.default.accept_ra=3]", "from 0 to 2"),
    (
      """
      sysctls:
        net.ipv6.conf.all.disable_ipv6: 1
        net.ipv6.conf.default.disable_ipv6: 0
      """, "must use the same value"
    ),
    ("sysctls: [kernel.msgmax=8192]\nruntime: custom-handler", "Apple Linux runtime"),
  ])
  func rejectsUnsafeNativeSysctlsBeforeLaunch(_ settings: String, diagnostic: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    #expect(result.status == 1)
    #expect(result.error.contains(diagnostic), Comment(rawValue: result.error))
    #expect(result.arguments.isEmpty)
  }

  @Test(arguments: [
    "kernel.hostname=worker", "net.ipv4../kernel/core_pattern=oops",
    "net.ipv4.ip_local_port_range=32768 60999", "kernel.sem=250 32000 32",
  ])
  func rejectsUnsafeSysctlOperandsInTheNativeCommand(_ assignment: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "__create", "--name", fixture.containerID, "--sysctl", assignment, "alpine:3.23",
    ])
    #expect(result.status == 1)
    #expect(result.error.contains(assignment), Comment(rawValue: result.error))
  }

  @Test(arguments: [
    "1024", "1024 1025 1026", "0 65535", "1024 65536", "1025 1024", "01024 2048", "+1024 2048",
    #"1024 2048" sysctl.net.ipv4.ip_forward=1"#,
  ])
  func rejectsMalformedGuestLocalPortRanges(_ range: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(
      """
      sysctls:
        net.ipv4.ip_unprivileged_port_start: 0
        net.ipv4.ip_local_port_range: '\(range)'
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    #expect(result.status == 1)
    #expect(result.error.contains("canonical decimal ports"), Comment(rawValue: result.error))
    #expect(result.arguments.isEmpty)
  }

  @Test(arguments: ["", "NET_RAW,NET_ADMIN"])
  func rejectsInvalidCapabilityOperands(_ capability: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("")
    let result = try fixture.invoke([
      "run", "--rm", "-T", "--no-deps", "--cap-add", capability, "app", "true",
    ])
    #expect(result.status == 1)
    #expect(result.error.contains("unknown Linux capability"))
    #expect(result.arguments.isEmpty)
  }

  @Test func runDetectsRedirectedOutputAndHonorsExplicitTTY() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("")
    var master: Int32 = -1
    var slave: Int32 = -1
    try #require(openpty(&master, &slave, nil, nil, nil) == 0)
    defer { close(master) }
    let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    let automatic = try fixture.invoke(
      ["run", "--rm", "--no-deps", "app", "true"], input: terminal)
    try #require(automatic.status == 0, Comment(rawValue: automatic.error))
    #expect(!automatic.arguments.contains("--tty"))

    let forced = try fixture.invoke(
      ["run", "--rm", "--no-deps", "--tty", "app", "true"], input: terminal)
    try #require(forced.status == 0, Comment(rawValue: forced.error))
    #expect(forced.arguments.contains("--tty"))
  }

  @Test(arguments: [
    ("security_opt: [seccomp=builtin]", "seccomp=builtin"),
    ("security_opt: [no-new-privileges:true]", "no-new-privileges:true"),
    ("security_opt: [no-new-privileges]", "no-new-privileges"),
    ("security_opt: [apparmor=custom]", "apparmor=custom"),
    ("security_opt: [label=type:custom]", "label=type:custom"),
    ("userns_mode: private", "userns_mode"),
    ("userns_mode: host\nruntime: custom-handler", "userns_mode"),
    ("umask: '077'", "umask"),
    ("umask: 0", "umask"),
    ("umask: '022'\nruntime: custom-handler", "umask"),
    ("blkio_config: {weight: 500}", "blkio_config.weight"),
    (
      "blkio_config: {device_read_bps: [{path: /dev/sda, rate: 1mb}]}",
      "blkio_config.device_read_bps"
    ),
    ("mem_reservation: 256m", "mem_reservation"),
    ("mem_swappiness: 1", "mem_swappiness"),
    ("mem_swappiness: -1\nruntime: custom-handler", "mem_swappiness"),
    ("memswap_limit: -1\nruntime: custom-handler", "memswap_limit"),
    ("mem_limit: 256m\nmemswap_limit: 256m", "memswap_limit"),
    ("cpu_shares: 512", "cpu_shares"),
    ("cpu_percent: '50.0'", "cpu_percent"),
    ("cpu_rt_runtime: 400ms", "cpu_rt_runtime"),
    ("cpu_shares: 1024\nruntime: custom-handler", "cpu_shares"),
    (
      "deploy: {placement: {constraints: [node.role==worker]}, resources: {limits: {pids: 20}}}",
      "deploy.resources.limits.pids"
    ),
    ("group_add: ['staff:other']", "group_add"),
    ("user: '1000:staff'\ngroup_add: [staff]\nruntime: custom-handler", "group_add"),
    ("credential_spec: {file: identity.json}", "credential_spec"),
    ("cpus: 0.5", "whole number"),
    ("mem_limit: 199m", "200 MiB"),
    ("stop_grace_period: -9223372036854775808ns", "stop_grace_period"),
    ("stop_grace_period: 9223372036854775808ns", "stop_grace_period"),
    ("stop_signal: SIGUNKNOWN", "invalid signal"),
  ])
  func rejectsRuntimeSettingsWithoutAnEquivalent(_ setting: String, diagnostic: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(setting)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app"])
    #expect(result.status == 1)
    #expect(result.error.contains(diagnostic))
    #expect(result.arguments.isEmpty)
  }

  @Test(arguments: [
    "cpu_percent: 0.0", "cpu_percent: '0.0'", "cpu_rt_period: 0us", "cpu_rt_runtime: 0s",
    "blkio_config: {weight: 0}",
    """
    blkio_config:
      device_read_bps: []
      device_read_iops: []
      device_write_bps: []
      device_write_iops: []
      weight_device: []
    """,
  ])
  func launchesWithNeutralResourceSettings(_ setting: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    let command = ["run", "--name", fixture.containerID, "--rm", "-T", "--no-deps", "app", "true"]
    try fixture.writeService("")
    let baseline = try fixture.invoke(command)
    try #require(baseline.status == 0, Comment(rawValue: baseline.error))

    try fixture.writeService(setting)
    let configured = try fixture.invoke(command)
    try #require(configured.status == 0, Comment(rawValue: configured.error))
    try expectEquivalentLaunch(configured.arguments, baseline.arguments)
  }

  @Test func preservesExplicitResourceDefaultsOnTheNativeRuntime() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    let command = ["run", "--name", "settings-resource-defaults", "--rm", "-T", "--no-deps", "app"]
    try fixture.writeService("mem_limit: 256m")
    let baseline = try fixture.invoke(command + ["true"])
    try #require(baseline.status == 0, Comment(rawValue: baseline.error))

    try fixture.writeService(
      """
      mem_limit: 256m
      cpu_shares: 1024
      mem_swappiness: -1
      memswap_limit: -1
      """)
    let configured = try fixture.invoke(command + ["true"])
    try #require(configured.status == 0, Comment(rawValue: configured.error))
    try expectEquivalentLaunch(configured.arguments, baseline.arguments)
  }

  private func expectEquivalentLaunch(_ configured: [String], _ baseline: [String]) throws {
    let runLabel = "com.docker.compose.run-id="
    func runID(_ arguments: [String]) throws -> UUID {
      let ids = zip(arguments, arguments.dropFirst()).filter {
        $0.0 == "--label" && $0.1.hasPrefix(runLabel)
      }
      try #require(ids.count == 1)
      return try #require(UUID(uuidString: String(ids[0].1.dropFirst(runLabel.count))))
    }
    func stableArguments(_ arguments: [String]) -> [String] {
      arguments.filter {
        !$0.hasPrefix("com.docker.compose.config-hash=") && !$0.hasPrefix(runLabel)
      }
    }
    let configuredID = try runID(configured)
    let baselineID = try runID(baseline)
    #expect(configuredID != baselineID)
    #expect(stableArguments(configured) == stableArguments(baseline))
  }

  @Test(arguments: [
    ("deploy: {mode: replicated, replicas: 2}", "deploy.mode", 2),
    ("deploy: {mode: replicated-job, replicas: 2}", "deploy.mode", 2),
    ("deploy: {mode: global-job, replicas: 2}", "deploy.mode", 2),
    ("deploy: {mode: replicated-job, replicas: 0}", "deploy.mode", 0),
    ("deploy: {mode: probenonstandard}", "deploy.mode", 1),
    ("deploy: {endpoint_mode: vip}", "deploy.endpoint_mode", 1),
    ("deploy: {endpoint_mode: dnsrr}", "deploy.endpoint_mode", 1),
  ])
  func warnsAboutIgnoredSwarmSettingsAndPlansReplicas(
    _ settings: String, field: String, count: Int
  ) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)

    let config = try fixture.invoke(["config", "--quiet"])
    try #require(config.status == 0, Comment(rawValue: config.error))
    #expect(config.error.contains("Ignoring Swarm settings: \(field)"))

    let result = try fixture.invoke(["--dry-run", "create", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error.contains("Ignoring Swarm settings: \(field)"))
    let creates = result.error.split(separator: "\n").filter {
      $0.hasPrefix("[dry-run] container create \(fixture.project)-app-")
    }
    #expect(creates.count == count)
  }

  @Test func warnsAboutEndpointModeOnRunAndSkipsInventoryAndRawConfig() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("deploy: {endpoint_mode: vip}")
    let run = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(run.status == 0, Comment(rawValue: run.error))
    #expect(run.error.contains("Ignoring Swarm settings: deploy.endpoint_mode"))
    #expect(run.arguments.suffix(2) == ["alpine:3.23", "true"])

    try fixture.recordRunningContainer(from: run.arguments)
    let restart = try fixture.invoke(["--dry-run", "restart", "app"])
    try #require(restart.status == 0, Comment(rawValue: restart.error))
    #expect(restart.error.contains("[dry-run] container start \(fixture.containerID)"))
    #expect(!restart.error.contains("deploy.endpoint_mode"))

    let raw = try fixture.invoke(["config", "--no-interpolate", "--quiet"])
    try #require(raw.status == 0, Comment(rawValue: raw.error))
    #expect(!raw.error.contains("deploy.endpoint_mode"))
  }

  @Test(arguments: [
    ("deploy: {replicas: 2}", 2),
    ("deploy: {mode: \"\"}", 1),
    ("deploy: {endpoint_mode: \"\"}", 1),
    ("deploy: {placement: {constraints: [], preferences: [], max_replicas_per_node: 0}}", 1),
  ])
  func plansReplicasWithoutSwarmWarnings(_ settings: String, count: Int) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(settings)
    let result = try fixture.invoke(["--dry-run", "create", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(!result.error.contains("Ignoring Swarm settings"))
    let creates = result.error.split(separator: "\n").filter {
      $0.hasPrefix("[dry-run] container create \(fixture.project)-app-")
    }
    #expect(creates.count == count)
  }

  @Test func warnsAboutSwarmSettingsAndPreservesContainerMetadata() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(
      """
      mem_swappiness: 0
      labels: {metadata: container}
      deploy:
        labels: {metadata: swarm, layer: swarm}
        rollback_config: {parallelism: 2}
        update_config: {order: start-first}
        placement: {preferences: [{spread: node.labels.zone}]}
        resources:
          limits: {memory: 256m}
          reservations: {cpus: "0.5"}
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let memory = try #require(result.arguments.firstIndex(of: "--memory"))
    #expect(result.arguments[memory + 1] == "256M")
    #expect(result.arguments.contains("metadata=container"))
    #expect(!result.arguments.contains("layer=swarm"))
    #expect(result.arguments.contains("com.docker.compose.depends_on="))
    #expect(result.arguments.contains("com.docker.compose.version=\(Compose.version)"))
    #expect(!result.arguments.contains("--cpus"))
    for field in [
      "deploy.labels", "deploy.placement.preferences", "deploy.resources.reservations.cpus",
      "deploy.rollback_config", "deploy.update_config",
    ] {
      #expect(result.error.contains(field))
    }
  }

  @Test func comparesServiceAndDeployCPUsAtDockerPrecision() throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(
      """
      cpus: 1.000000001
      deploy:
        resources:
          limits: {cpus: "0.999999999", memory: 256m}
      """)
    let result = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let index = try #require(result.arguments.firstIndex(of: "--cpus"))
    #expect(result.arguments[index + 1] == "1")
    #expect(result.arguments.filter { $0 == "--cpus" }.count == 1)
  }

  @Test(arguments: ["-1", "-2", "2147483648"])
  func usesTheConfiguredSignalWithoutEscalatingBeforeExit(_ timeout: String) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService("stop_signal: SIGUSR1")
    let launched = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(launched.status == 0)
    try fixture.recordRunningContainer(from: launched.arguments)
    let stopped = try fixture.invoke(["stop", "--timeout", timeout, "app"])
    #expect(stopped.status == 0)
    #expect(stopped.arguments == ["kill", "--signal", "SIGUSR1", "--", fixture.containerID])
    #expect(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("exited").path))
  }

  @Test(arguments: [
    ("stop_signal: SIGUSR1\nstop_grace_period: 1500ms", ["--time", "1", "--signal", "SIGUSR1"]),
    ("stop_signal: SIGRTMAX-1\nstop_grace_period: 250ms", ["--time", "0", "--signal", "63"]),
    ("stop_grace_period: -250ms", ["--time", "0"]),
    ("", ["--time", "10"]),
  ])
  func stopsWithTheSettingsAtCreation(_ setting: String, expected: [String]) throws {
    let fixture = try RuntimeSettingsFixture()
    defer { fixture.remove() }
    try fixture.writeService(setting)
    let launched = try fixture.invoke(["run", "--rm", "-T", "--no-deps", "app", "true"])
    try #require(launched.status == 0, Comment(rawValue: launched.error))
    try fixture.recordRunningContainer(from: launched.arguments)
    try fixture.writeService("stop_signal: SIGINT\nstop_grace_period: 3s")
    let stopped = try fixture.invoke(["stop", "app"])
    try #require(stopped.status == 0, Comment(rawValue: stopped.error))
    #expect(stopped.arguments == ["stop"] + expected + ["--", fixture.containerID])
    let overridden = try fixture.invoke(["stop", "--timeout", "7", "app"])
    try #require(overridden.status == 0, Comment(rawValue: overridden.error))
    #expect(
      overridden.arguments == ["stop", "--time", "7"] + Array(expected.dropFirst(2))
        + ["--", fixture.containerID])
  }
}

private struct RuntimeSettingsFixture {
  let directory: URL
  let project: String

  var containerID: String { "\(project)-app-1" }

  init() throws {
    project = "settings-\(UUID().uuidString.prefix(12).lowercased())"
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(project)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let stub = directory.appendingPathComponent("container")
    try #"""
    #!/bin/sh
    set -eu
    case "$1" in
      list)
        if [ -f signaled ]; then
          if [ -f observed ]; then
            touch exited
            sed 's/"running"/"stopped"/' inventory
          else
            touch observed
            cat inventory
          fi
        elif [ -f inventory ]; then
          cat inventory
        else
          printf '[]\n'
        fi ;;
      kill)
        if [ "$3" = KILL ]; then exit 92; fi
        printf '%s\0' "$@" > arguments
        touch signaled ;;
      image) [ "$2" = inspect ]; printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]\n' 1 ;;
      run|stop) printf '%s\0' "$@" > arguments ;;
      *) exit 90 ;;
    esac
    """#.write(to: stub, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func writeService(_ options: String) throws {
    let body = options.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n")
    try """
    name: \(project)
    services:
      app:
        image: alpine:3.23
        pull_policy: never
        network_mode: none
    \(body)
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
  }

  func recordRunningContainer(from arguments: [String]) throws {
    var labels: Object = [:]
    for index in arguments.indices where arguments[index] == "--label" {
      let pair = arguments[index + 1].split(
        separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      labels[String(pair[0])] = .string(String(pair[1]))
    }
    labels["com.docker.compose.oneoff"] = "False"
    let record: Value = [
      [
        "id": .string(containerID), "configuration": ["labels": .object(labels)],
        "status": ["state": "running"],
      ]
    ]
    try record.json().write(
      to: directory.appendingPathComponent("inventory"), atomically: true, encoding: .utf8)
  }

  func invoke(_ arguments: [String], input: FileHandle = .nullDevice) throws -> (
    status: Int32, error: String, arguments: [String]
  ) {
    let recorded = directory.appendingPathComponent("arguments")
    if FileManager.default.fileExists(atPath: recorded.path) {
      try FileManager.default.removeItem(at: recorded)
    }
    let child = Process()
    child.executableURL = try composeExecutable()
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]
    child.standardInput = input
    child.standardOutput = FileHandle.nullDevice
    let stderr = Pipe()
    child.standardError = stderr
    try child.run()
    let diagnostics = stderr.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    let raw = (try? Data(contentsOf: recorded)) ?? Data()
    let argv = raw.split(separator: 0, omittingEmptySubsequences: false).dropLast().map {
      String(decoding: $0, as: UTF8.self)
    }
    return (child.terminationStatus, String(decoding: diagnostics, as: UTF8.self), argv)
  }
}
