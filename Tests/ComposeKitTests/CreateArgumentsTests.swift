import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing

@testable import ComposeKit

struct CreateArgumentsTests {
  @Test func rendersProcessAndOwnership() throws {
    let service: Value = [
      "image": "busybox:latest", "entrypoint": ["/bin/sh", "-c"],
      "command": ["printf '%s' hello", "--literal"],
      "environment": ["EMPTY": "", "TOKEN": "a=b"], "labels": ["purpose": "test"],
      "user": "1000:1001",
      "working_dir": "/work dir", "cap_drop": ["ALL"], "cap_add": ["net_raw"], "read_only": true,
      "init": true, "tty": true, "stdin_open": true,
      "ulimits": ["nofile": ["soft": 128, "hard": 256]],
      "cpus": 1, "mem_limit": "256MiB", "shm_size": "32m", "platform": "linux/arm64",
    ]
    let engine = makeEngine(service)
    let argv = try engine.containerLaunch(service: "app", index: 2, name: "demo-app-2").arguments
    #expect(argv.prefix(3) == ["create", "--name", "demo-app-2"])
    #expect(argv.suffix(4) == ["busybox:latest", "-c", "printf '%s' hello", "--literal"])
    #expect(values("--label", in: argv).contains("com.docker.compose.project=demo"))
    #expect(values("--label", in: argv).contains("com.docker.compose.service=app"))
    #expect(values("--label", in: argv).contains("com.docker.compose.container-number=2"))
    #expect(values("--label", in: argv).contains("com.docker.compose.oneoff=False"))
    #expect(
      values("--label", in: argv).contains(
        "com.docker.compose.config-hash=\(try engine.project.serviceHash("app"))"))
    #expect(values("--label", in: argv).contains("purpose=test"))
    #expect(values("--env", in: argv) == ["EMPTY=", "HOSTNAME=demo-app-2", "TOKEN=a=b"])
    #expect(values("--entrypoint", in: argv) == ["/bin/sh"])
    #expect(values("--user", in: argv) == ["1000:1001"])
    #expect(values("--workdir", in: argv) == ["/work dir"])
    #expect(values("--cap-add", in: argv) == ["CAP_NET_RAW"])
    #expect(values("--cap-drop", in: argv) == ["ALL"])
    #expect(values("--ulimit", in: argv) == ["nofile=128:256"])
    #expect(values("--cpus", in: argv) == ["1"])
    #expect(values("--memory", in: argv) == ["256M"])
    #expect(values("--shm-size", in: argv) == ["33554432"])
    #expect(values("--platform", in: argv) == ["linux/arm64"])
    #expect(["--read-only", "--init", "--tty", "--interactive"].allSatisfy { argv.contains($0) })
  }

  @Test func oneOffOverridesAndKeepsArgumentsVerbatim() throws {
    let opts = try Options.parse([
      "run", "--detach", "--rm", "--no-tty", "--interactive=false", "--entrypoint", "/bin/echo -n",
      "--env", "TOKEN=new", "--env", "HOST_VALUE", "--label", "purpose=override", "--user", "1000",
      "--workdir", "/job", "-l", "empty=", "--labels", "payload=a,b",
      "--cap-drop", "NET_RAW", "--publish", "127.0.0.1:8123:80/udp", "--volume", "data:/work:ro",
      "app",
      "hello world", "--arg",
    ])
    let service: Value = [
      "image": "busybox", "entrypoint": ["/bin/false"], "command": ["discard"],
      "environment": ["TOKEN": "base"],
      "labels": ["purpose": "base"], "cap_add": ["NET_RAW"], "tty": true, "stdin_open": true,
      "ports": [["target": 80, "published": "8080"]],
    ]
    let engine = makeEngine(
      service, root: ["volumes": ["data": ["name": "demo_data"]]], options: opts)
    let argv = try engine.containerLaunch(
      service: "app", index: 1, name: "one-off", oneOff: true,
      command: Array(opts.arguments.dropFirst())
    ).arguments
    #expect(argv.prefix(3) == ["create", "--name", "one-off"])
    #expect(argv.suffix(4) == ["busybox", "-n", "hello world", "--arg"])
    #expect(values("--entrypoint", in: argv) == ["/bin/echo"])
    #expect(values("--env", in: argv) == ["HOSTNAME=one-off", "HOST_VALUE=host", "TOKEN=new"])
    #expect(values("--label", in: argv).contains("com.docker.compose.oneoff=True"))
    #expect(values("--label", in: argv).contains("purpose=override"))
    #expect(values("--label", in: argv).contains("empty="))
    #expect(values("--label", in: argv).contains("payload=a,b"))
    #expect(values("--user", in: argv) == ["1000"])
    #expect(values("--workdir", in: argv) == ["/job"])
    #expect(values("--cap-add", in: argv).isEmpty)
    #expect(values("--cap-drop", in: argv) == ["CAP_NET_RAW"])
    #expect(values("--publish", in: argv) == ["127.0.0.1:8123:80/udp"])
    #expect(values("--mount", in: argv) == ["type=volume,target=/work,source=demo_data,readonly"])
    #expect(!argv.contains("--detach"))
    #expect(!argv.contains("--rm"))
    #expect(!argv.contains("--tty"))
    #expect(!argv.contains("--interactive"))
  }

  @Test(arguments: [("-it", true), ("--tty=f", false), ("--no-TTY=F", true)])
  func oneOffTTYOptionsReachTheContainerCommand(flag: String, tty: Bool) throws {
    let options = try Options.parse(["run", flag, "--labels", "origin=cli", "app", "true"])
    let engine = makeEngine(["image": "busybox"], options: options)
    let argv = try engine.containerLaunch(
      service: "app", index: 1, name: "one-off", oneOff: true, command: ["true"]
    ).arguments
    #expect(argv.contains("--tty") == tty)
    #expect(values("--label", in: argv).contains("origin=cli"))
  }

  @Test func runPreservesEqualsSignsInTheLastLabelValue() throws {
    let options = try Options.parse(["run", "-l", "key=first", "--label", "key=x=y,z=w", "app"])
    let engine = makeEngine(["image": "busybox"], options: options)
    let argv = try engine.containerLaunch(
      service: "app", index: 1, name: "one-off", oneOff: true, command: ["true"]
    ).arguments
    #expect(argv.first == "__run")
    #expect(values("--label", in: argv).filter { $0.hasPrefix("key=") } == ["key=x=y,z=w"])
  }

  @available(macOS 26, *)
  @Test func gatewayAndMACPrioritiesAreIndependentAndDNSSearchIsPreserved() throws {
    let service: Value = [
      "networks": [
        "backend": ["aliases": ["DB", "db"], "priority": 100],
        "frontend": ["gw_priority": 1],
      ],
      "mac_address": "02:42:ac:11:00:02",
      "dns": ["1.1.1.1"], "dns_search": ["example.test"], "dns_opt": ["ndots:1"],
    ]
    let networks: Value = ["backend": ["name": "demo_backend"], "frontend": ["name": "shared"]]
    let engine = makeEngine(service, root: ["networks": networks])
    let first = try engine.containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    let second = try engine.containerLaunch(service: "app", index: 2, name: "demo-app-2").arguments
    let attachments = ["shared", "demo_backend,mac=02:42:ac:11:00:02"]
    #expect(values("--network", in: first) == attachments)
    #expect(values("--network", in: second) == attachments)
    #expect(values("--dns-search", in: first) == ["example.test"])
    #expect(values("--dns-search", in: second) == ["example.test"])
    #expect(values("--dns", in: first) == ["1.1.1.1"])
    #expect(values("--dns-option", in: first) == ["ndots:1"])
    let run = try engine.containerLaunch(service: "app", index: 1, name: "one-off", oneOff: true)
      .arguments
    #expect(values("--network", in: run) == attachments)
  }

  @available(macOS 26, *)
  @Test func prefersAnEgressGatewayOverAHigherPriorityInternalNetwork() throws {
    let service: Value = [
      "extra_hosts": ["mac-host=host-gateway"], "mac_address": "02:42:ac:11:00:02",
      "networks": ["isolated": ["priority": 100, "gw_priority": 100], "egress": .null],
    ]
    let networks: Value = [
      "isolated": ["name": "demo_isolated", "internal": true], "egress": ["name": "demo_egress"],
    ]
    let engine = makeEngine(service, root: ["networks": networks])
    let launch = try engine.containerLaunch(service: "app", index: 1, name: "demo-app-1")
    #expect(
      values("--network", in: launch.arguments) == [
        "demo_egress", "demo_isolated,mac=02:42:ac:11:00:02",
      ])
    #expect(launch.hosts?.gatewayNetwork == "demo_egress")
  }

  @available(macOS 26, *)
  @Test func appliesBridgeMTUAndNormalizesEquivalentServiceAndEndpointMACs() throws {
    let service: Value = [
      "mac_address": "02-42-AC-11-00-02",
      "networks": ["backend": ["mac_address": "02:42:ac:11:00:02"], "frontend": .null],
    ]
    let networks: Value = [
      "backend": [
        "name": "demo_backend", "driver_opts": ["com.docker.network.driver.mtu": "1400"],
      ],
      "frontend": ["name": "demo_frontend"],
    ]
    let launch = try makeEngine(service, root: ["networks": networks]).containerLaunch(
      service: "app", index: 1, name: "demo-app-1")
    #expect(
      values("--network", in: launch.arguments)
        == ["demo_backend,mac=02:42:ac:11:00:02,mtu=1400", "demo_frontend"])
  }

  @Test func keepsExplicitDNSConfigurationWithNoNetworkAttachment() throws {
    let launch = try makeEngine([
      "network_mode": "none", "dns": ["127.0.0.1"],
      "dns_opt": ["ndots:1"], "dns_search": ["example.test"],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    #expect(values("--network", in: launch.arguments) == ["none"])
    #expect(values("--dns", in: launch.arguments) == ["127.0.0.1"])
    #expect(values("--dns-option", in: launch.arguments) == ["ndots:1"])
    #expect(values("--dns-search", in: launch.arguments) == ["example.test"])
    #expect(!launch.arguments.contains("--no-dns"))
  }

  @Test func mountsGeneratedHostsForExternalLinksOnTheBuiltInNetwork() throws {
    let launch = try makeEngine([
      "network_mode": "bridge", "external_links": ["existing:database", "standalone"],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    #expect(values("--volume", in: launch.arguments).contains { $0.hasSuffix(":/etc/hosts:ro") })
  }

  @Test func usesReadOnlyHostFileMountsAndExplicitTmpfsOptions() throws {
    let service: Value = [
      "volumes": [
        ["type": "bind", "source": "/var/tmp", "target": "/host tmp", "read_only": true],
        ["type": "volume", "source": "data", "target": "/data", "volume": ["nocopy": true]],
        ["type": "volume", "target": "/scratch"],
        [
          "type": "tmpfs", "target": "/long", "tmpfs": ["mode": 448, "size": "64k"],
          "read_only": true,
        ],
      ],
      "tmpfs": ["/short:mode=0750,size=128k,nosuid"],
      "secrets": [["source": "passwd"]], "configs": [["source": "hosts", "target": "host.conf"]],
    ]
    let root: Object = [
      "volumes": ["data": ["name": "mounted_data"]], "secrets": ["passwd": ["file": "/etc/passwd"]],
      "configs": ["hosts": ["file": "/etc/hosts"]],
    ]
    let launch = try makeEngine(service, root: root).containerLaunch(
      service: "app", index: 1, name: "demo-app-1"
    )
    let argv = launch.arguments
    let anonymous = try #require(launch.newAnonymousVolumes.first?.name)
    #expect(
      values("--volume", in: argv) == [
        "/var/tmp:/host tmp:ro", "/etc/passwd:/run/secrets/passwd:ro", "/etc/hosts:/host.conf:ro",
      ])
    #expect(
      values("--mount", in: argv) == [
        "type=volume,target=/data,source=mounted_data",
        "type=volume,target=/scratch,source=\(anonymous)",
      ])
    #expect(
      values("--tmpfs", in: argv) == [
        "/long:size=65536,mode=700,ro", "/short:mode=750,size=131072,nosuid",
      ])
  }

  @Test(arguments: [[], [""]])
  func onlyClearsAnEntrypointWhenTheReplacementCommandCanBeEncoded(_ entrypoint: [String]) throws {
    let value = Value.array(entrypoint.map(Value.string))
    let cleared = makeEngine(["entrypoint": value, "command": ["/bin/echo", "one argument"]])
    let argv = try cleared.containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    #expect(values("--entrypoint", in: argv) == ["/bin/echo"])
    #expect(argv.suffix(2) == ["busybox", "one argument"])
    #expect(throws: ComposeError.self) {
      try makeEngine(["entrypoint": value, "command": []]).containerLaunch(
        service: "app", index: 1, name: "demo-app-1")
    }
  }

  @Test(
    arguments: [
      ["network_mode": "host"], ["network_mode": "service:another"],
      ["network_mode": "container:another"], ["hostname": "bad/name"],
      ["hostname": "invalid..label"], ["domainname": "bad domain"],
      ["hostname": .string(String(repeating: "x", count: 63) + ".a")],
      ["domainname": .string(String(repeating: "x", count: 63) + ".a")],
      ["external_links": ["another:"]], ["external_links": ["bad name:alias"]],
      ["external_links": ["another:alias:more"]],
      ["external_links": ["another:alias"], "network_mode": "none"],
      [
        "external_links": ["another:alias"],
        "volumes": [["type": "bind", "source": "/etc/hosts", "target": "/etc/hosts"]],
      ],
      ["security_opt": ["no-new-privileges:true"]],
      ["privileged": true],
      ["ports": [["target": 80, "published": "9000-8000"]]], ["cpus": "0.5"],
      [
        "volumes": [
          ["type": "bind", "source": "/etc", "target": "/etc2", "bind": ["propagation": "rshared"]]
        ]
      ],
      ["labels": ["com.docker.compose.project": "foreign"]],
      ["deploy": ["resources": ["limits": ["pids": 8]]]],
    ] as [Value]) func rejectsUnrepresentableSettings(_ service: Value)
  {
    #expect(throws: ComposeError.self) {
      try makeEngine(service).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    }
  }

  @Test func passesOneSupplementalGroupWithoutChangingTheImageUser() throws {
    let argv = try makeEngine(["group_add": ["7654", "7654"]])
      .containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    #expect(values("--gid", in: argv) == ["7654"])
    #expect(values("--user", in: argv).isEmpty)
    #expect(values("--uid", in: argv).isEmpty)
  }

  @Test func matchesDockerCapabilityPrecedence() throws {
    let addWins = try makeEngine([
      "cap_add": ["net_raw"], "cap_drop": ["ALL", "CAP_NET_RAW", "SYS_ADMIN"],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    #expect(values("--cap-add", in: addWins) == ["CAP_NET_RAW"])
    #expect(values("--cap-drop", in: addWins) == ["ALL", "CAP_SYS_ADMIN"])

    let addAll = try makeEngine([
      "cap_add": ["ALL"], "cap_drop": ["ALL", "CAP_NET_RAW"],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    #expect(values("--cap-add", in: addAll) == ["ALL"])
    #expect(values("--cap-drop", in: addAll) == ["ALL", "CAP_NET_RAW"])
  }

  @Test func resolvesSupplementalGroupNamesFromTheSelectedImage() throws {
    let launch = try makeEngine([
      "group_add": ["dialout", "18", "audio", "wheel", "dialout"], "user": "1000:1001",
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    let groups = Data(
      """
      # wheel:x:0:
      dialout:x:20:root
      audio:x:18:
      wheel::10:root
      wheel:x:42:
      """.utf8)
    let config = try nativeConfiguration(launch, groups: groups)
    #expect(config.initProcess.supplementalGroups == [10, 18, 20])
    #expect(config.initProcess.user.description == "1000:1001")
    let error = #expect(throws: ComposeError.self) {
      try nativeConfiguration(launch, groups: Data("audio:x:18:\nwheel:x:10:".utf8))
    }
    #expect(error?.description.contains("dialout") == true)
  }

  @Test func addsSupplementalGroupsToTheRunUserOverride() throws {
    var options = Options(command: "run")
    options.flags["user"] = ["1000:1001"]
    let launch = try makeEngine(["group_add": ["7654", "8123", "7654", "1001"]], options: options)
      .containerLaunch(service: "app", index: 1, name: "demo-app-1", oneOff: true)
    let config = try nativeConfiguration(launch)
    #expect(config.initProcess.user.description == "1000:1001")
    #expect(config.initProcess.supplementalGroups == [7654, 8123])
  }

  @Test func emptyRunOverridesPreserveTheServiceIdentityAndWorkingDirectory() throws {
    var options = Options(command: "run")
    options.flags["user"] = [""]
    options.flags["workdir"] = [""]
    let config: Value = ["user": "1000:1001", "working_dir": "/work"]
    let argv = try makeEngine(config, options: options).containerLaunch(
      service: "app", index: 1, name: "demo-app-1", oneOff: true
    ).arguments
    #expect(values("--user", in: argv) == ["1000:1001"])
    #expect(values("--workdir", in: argv) == ["/work"])

    let launch = try makeEngine(["user": "1000:1001", "group_add": ["7654"]], options: options)
      .containerLaunch(service: "app", index: 1, name: "demo-app-1", oneOff: true)
    let process = try nativeConfiguration(launch).initProcess
    #expect(process.user.description == "1000:1001")
    #expect(process.supplementalGroups == [7654])
  }

  @Test func usesTheNativeDefaultsForExplicitDefaultSettings() throws {
    let argv = try makeEngine([
      "cgroup": "private", "ipc": "private", "isolation": "default",
      "security_opt": ["no-new-privileges=false"], "pids_limit": -1, "memswap_limit": 0,
      "cpu_period": 100_000,
      "deploy": [
        "mode": "replicated", "placement": ["constraints": [], "preferences": []],
        "resources": ["reservations": ["devices": []]],
      ],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    let baseline = try makeEngine([:]).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    #expect(
      argv.filter { !$0.hasPrefix("com.docker.compose.config-hash=") }
        == baseline.arguments.filter { !$0.hasPrefix("com.docker.compose.config-hash=") })
  }

  @Test func mapsAWholeCPUQuotaAtTheNativePeriod() throws {
    let argv = try makeEngine([
      "runtime": "container-runtime-linux", "cpu_period": 100_000, "cpu_quota": 100_000,
      "deploy": ["resources": ["limits": ["memory": "256m"]]],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1").arguments
    #expect(values("--cpus", in: argv) == ["1"])
    #expect(values("--memory", in: argv) == ["256M"])
  }

  @Test func ignoresZeroSwappinessAtLaunchWithoutChangingDockerConfigOutput() throws {
    let source: Value = ["image": "busybox", "mem_swappiness": 0]
    let directory = URL(fileURLWithPath: "/tmp/demo")
    let runtime = try Normalizer.service(
      source, name: "app", directory: directory, options: Options(command: "create"))
    let network: Object = ["networks": ["default": ["name": "demo-default"]]]
    let launch = try makeEngine(runtime, root: network).containerLaunch(
      service: "app", index: 1, name: "demo-app-1")
    var withoutSwappiness = runtime
    withoutSwappiness["mem_swappiness"] = .null
    let baseline = try makeEngine(withoutSwappiness, root: network).containerLaunch(
      service: "app", index: 1, name: "demo-app-1")
    #expect(
      launch.arguments.filter { !$0.hasPrefix("com.docker.compose.config-hash=") }
        == baseline.arguments.filter { !$0.hasPrefix("com.docker.compose.config-hash=") })
    let rendered = try Normalizer.service(
      source, name: "app", directory: directory, options: Options(command: "config"))
    #expect(rendered["mem_swappiness"].isNull)
  }

  @Test(
    arguments: [
      ["group_add": ["7654", "8123"], "runtime": "other"], ["group_add": ["dialout:1"]],
      ["group_add": ["-1"]], ["group_add": ["4294967295"]],
      ["pids_limit": 8], ["memswap_limit": "1G"], ["cpu_count": 1, "cpus": 2],
      ["cpu_period": 50_000], ["cpu_quota": 50_000], ["cpu_quota": -1],
      ["cpu_quota": 100_000, "cpus": 1], ["cpu_period": 100_000, "cpus": 1],
      ["cgroup": "host"], ["ipc": "shareable"], ["isolation": "process"],
      ["cgroup": "private", "runtime": "container-runtime-other"],
      ["security_opt": ["systempaths=unconfined"], "runtime": "container-runtime-other"],
      ["storage_opt": ["size": "1G"]],
      ["annotations": ["org.example.test": "value"]],
      ["deploy": ["resources": ["reservations": ["memory": "256m"]]]],
    ] as [Value]) func rejectsResourcesWithoutAnEquivalent(_ config: Value)
  {
    #expect(throws: ComposeError.self) {
      try makeEngine(config).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    }
  }

  @Test func usesLongMountSyntaxForDirectoriesWithColons() throws {
    let service: Value = [
      "volumes": [
        ["type": "bind", "source": "/etc", "target": "/some:directory", "read_only": true]
      ]
    ]
    let argv = try makeEngine(service).containerLaunch(service: "app", index: 1, name: "demo-app-1")
      .arguments
    #expect(
      values("--mount", in: argv) == ["type=bind,source=/etc,target=/some:directory,readonly"])
  }

  @Test(arguments: [false, true])
  func nativeLaunchAppliesIPCAndNetworkSysctls(oneOff: Bool) throws {
    let service: Value = [
      "sysctls": [
        "fs.mqueue.msg_max": 32,
        "kernel.msgmni": 1024,
        "kernel.sem": "250\t 32000 32 128",
        "kernel.shmmax": "18446744073692774399",
        "net.core.optmem_max": 65536,
        "net.ipv4.ip_unprivileged_port_start": 0,
        "net.ipv4.ip_local_port_range": "1 65535",
        "net.ipv4.tcp_congestion_control": "reno",
        "net.ipv4.tcp_rmem": "4096\t 131072 6291456",
        "net.ipv4.tcp_wmem": "4096 16384 4194304",
        "net.ipv6.conf.all.disable_ipv6": 1,
        "net.ipv6.conf.default.disable_ipv6": 1,
        "net.ipv6.conf.default.accept_ra": 2,
      ]
    ]
    let launch = try makeEngine(service).containerLaunch(
      service: "app", index: 1, name: "demo-app-1", oneOff: oneOff)
    let config = try nativeConfiguration(launch)
    #expect(
      config.sysctls == [
        "fs.mqueue.msg_max": "32",
        "kernel.msgmni": "1024",
        "kernel.sem": "250 32000 32 128",
        "kernel.shmmax": "18446744073692774399",
        "net.core.optmem_max": "65536",
        "net.ipv4.tcp_congestion_control": "reno",
        "net.ipv4.tcp_rmem": "4096 131072 6291456",
        "net.ipv4.tcp_wmem": "4096 16384 4194304",
        "net.ipv6.conf.all.disable_ipv6": "1",
        "net.ipv6.conf.default.disable_ipv6": "1",
        "net.ipv6.conf.default.accept_ra": "2",
      ])
    #expect(
      values("--kernel-arg", in: launch.arguments) == [
        "sysctl.net.ipv4.ip_unprivileged_port_start=0",
        #"sysctl.net.ipv4.ip_local_port_range="1 65535""#,
      ])
  }

  @Test func nativeMountsKeepLiteralDelimitersAndByteSizes() async throws {
    let service: Value = [
      "volumes": [
        ["type": "bind", "source": "/etc/hosts", "target": "/a:b,c=d", "read_only": true],
        ["type": "tmpfs", "target": "/small:tmp", "tmpfs": ["size": "64k", "mode": 0o700]],
        ["type": "tmpfs", "target": "/tmp:fs,x=y", "read_only": true],
      ],
      "configs": [["source": "settings", "target": "/mounted:config,with=delimiters"]],
    ]
    let launch = try makeEngine(service, root: ["configs": ["settings": ["file": "/etc/passwd"]]])
      .containerLaunch(service: "app", index: 1, name: "demo-app-1")
    try #require(launch.arguments.first == NativeCommand.create.rawValue)
    let request = try NativeLaunch.parse(Array(launch.arguments.dropFirst()))
    var mounts = [String: Filesystem]()
    for mount in request.filesystem {
      let share = try await mount.resolve()
      mounts[share.destination] = share
    }
    #expect(mounts.count == 4)
    #expect(mounts["/a:b,c=d"]?.source == "/etc/hosts")
    #expect(mounts["/a:b,c=d"]?.options == ["ro"])
    #expect(mounts["/small:tmp"]?.options == ["size=65536", "mode=700"])
    #expect(mounts["/tmp:fs,x=y"]?.isTmpfs == true)
    #expect(mounts["/tmp:fs,x=y"]?.options == ["ro"])
    #expect(mounts["/mounted:config,with=delimiters"]?.source == "/etc/passwd")
  }

  @Test func defaultsGeneratedSecretsToReadOnlyWorldReadableAndMasksWriteBits() throws {
    let service: Value = [
      "secrets": [["source": "token", "uid": "0", "gid": "0"]],
      "configs": [["source": "settings", "mode": "0766"]],
    ]
    let root: Object = [
      "secrets": ["token": ["environment": "HOST_VALUE"]],
      "configs": ["settings": ["content": "abc"]],
    ]
    let launch = try makeEngine(service, root: root).containerLaunch(
      service: "app", index: 1, name: "demo-app-1")
    let mounts = values("--volume", in: launch.arguments)
    let staged = launch.files.filter { file in
      mounts.contains { $0.hasPrefix(file.location.path + ":") }
    }
    #expect(staged.map(\.mode) == [0o444, 0o544])
    #expect(staged.map(\.contents) == [Data("host".utf8), Data("abc".utf8)])
    #expect(
      values("--volume", in: launch.arguments).first?.hasSuffix(":/run/secrets/token:ro") == true)
  }

  @Test func usesTheNamedVolumeOfAPlannedServiceAndKeepsExplicitTargets() throws {
    let service: Value = [
      "volumes_from": ["data:ro"],
      "volumes": [["type": "bind", "source": "/tmp", "target": "/other"]],
    ]
    let source: Value = [
      "image": "busybox",
      "volumes": [
        ["type": "volume", "source": "dataset", "target": "/data"],
        ["type": "bind", "source": "/etc", "target": "/other"],
      ],
    ]
    let engine = makeEngine(
      service, root: ["volumes": ["dataset": ["name": "dataset"]]], extraServices: ["data": source])
    let data = try engine.containerLaunch(service: "data", index: 1, name: "demo-data-1")
    let launch = try engine.containerLaunch(
      service: "app", index: 1, name: "demo-app-1", volumeSources: ["data"],
      exportedMounts: ["data": data.volumeExports])
    #expect(values("--volume", in: launch.arguments) == ["/tmp:/other"])
    #expect(
      values("--mount", in: launch.arguments) == [
        "type=volume,target=/data,source=dataset,readonly"
      ])
    #expect(launch.resources.volumes == ["dataset": .readOnly])
  }

  @Test func keepsOneAnonymousVolumeThroughNestedInheritance() throws {
    let app: Value = ["volumes_from": ["intermediate:rw"]]
    let intermediate: Value = ["volumes_from": ["data:ro"]]
    let source: Value = ["volumes": [["type": "volume", "target": "/scratch", "read_only": true]]]
    let engine = makeEngine(app, extraServices: ["data": source, "intermediate": intermediate])
    let data = try engine.containerLaunch(
      service: "data", index: 1, name: "demo-data-1")
    let name = try #require(data.newAnonymousVolumes.first?.name)
    #expect(UUID(uuidString: name) != nil)
    let middle = try engine.containerLaunch(
      service: "intermediate", index: 1, name: "demo-intermediate-1", volumeSources: ["data"],
      exportedMounts: ["data": data.volumeExports])
    let leaf = try engine.containerLaunch(
      service: "app", index: 1, name: "demo-app-1", volumeSources: ["intermediate"],
      exportedMounts: ["intermediate": middle.volumeExports])
    for launch in [data, middle, leaf] {
      #expect(launch.resources.volumes == [name: .readOnly])
      #expect(
        values("--mount", in: launch.arguments) == [
          "type=volume,target=/scratch,source=\(name),readonly"
        ])
    }
    #expect(middle.newAnonymousVolumes.isEmpty)
    #expect(leaf.newAnonymousVolumes.isEmpty)
  }

  @Test func reusesAnExistingAnonymousVolumeWhenConvergingASharedMount() throws {
    let priorName = "d8258054-1a53-42ee-a23d-b98bfe24c001"
    let existing = try ContainerRecord([
      "id": "demo-data-1", "status": ["state": "stopped"],
      "configuration": [
        "mounts": [["destination": "/scratch", "type": ["volume": ["name": .string(priorName)]]]]
      ],
    ])
    let service: Value = ["volumes": [["type": "volume", "target": "/scratch"]]]
    let launch = try makeEngine(service).containerLaunch(
      service: "app", index: 1, name: "demo-app-1", existing: existing,
      anonymousVolumes: [priorName])
    #expect(launch.newAnonymousVolumes.isEmpty)
    #expect(
      values("--mount", in: launch.arguments) == ["type=volume,target=/scratch,source=\(priorName)"]
    )
  }

  @Test func stagesFileBackedModeWithoutChangingTheHostFile() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let content = Data([0, 1, 2, 0xff])
    try content.write(to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    let service: Value = ["secrets": [["source": "token", "mode": "0750"]]]
    let roots: Object = ["secrets": ["token": ["file": .string(path.path)]]]
    let launch = try makeEngine(service, root: roots).containerLaunch(
      service: "app", index: 1, name: "demo-app-1")
    let mounts = values("--volume", in: launch.arguments)
    let secret = try #require(
      launch.files.first { file in
        mounts == ["\(file.location.path):/run/secrets/token:ro"]
      })
    #expect(secret.contents == content)
    #expect(secret.mode == 0o550)
    #expect(launch.files.filter { $0.location != secret.location }.allSatisfy { $0.mode == 0o600 })
    let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
  }

  @Test(arguments: ["uid", "gid"])
  func rejectsOwnershipAnAppleFileShareCannotRepresent(_ field: String) throws {
    let env: Object = ["secrets": ["token": ["environment": "HOST_VALUE"]]]
    let file: Object = ["configs": ["token": ["file": "/etc/hosts"]]]
    for (kind, root) in [("secrets", env), ("configs", file)] {
      let service: Value = .object([kind: [["source": "token", field: "12345", "mode": "0400"]]])
      #expect(throws: ComposeError.self) {
        try makeEngine(service, root: root).containerLaunch(
          service: "app", index: 1, name: "demo-app-1")
      }
    }
  }

  @Test(
    arguments: [
      ["source": "token", "mode": "0400", "uid": "0", "gid": "0"],
      ["source": "token", "mode": "0004"],
    ] as [Value])
  func rejectsAnExplicitAccessPolicyAnAppleFileShareCannotEnforce(_ reference: Value) throws {
    let service: Value = ["secrets": .array([reference])]
    let root: Object = ["secrets": ["token": ["environment": "HOST_VALUE"]]]
    #expect(throws: ComposeError.self) {
      try makeEngine(service, root: root).containerLaunch(
        service: "app", index: 1, name: "demo-app-1")
    }
  }

  @Test(arguments: ["hidden=payload", "=hidden", "hidden="])
  func preservesContainerLabelValuesWithEqualsSigns(_ value: String) throws {
    let service: Value = ["labels": ["rule": .string(value)]]
    let launch = try makeEngine(service).containerLaunch(
      service: "app", index: 1, name: "demo-app-1")
    let config = try nativeConfiguration(launch)
    #expect(config.labels["rule"] == value)
    #expect(config.labels[Label.project] == "demo")
    #expect(config.labels[Label.service] == "app")
  }

  @Test func setsTheGuestHostnameWithoutReplacingNetworkProperties() throws {
    let launch = try makeEngine(["hostname": "worker", "cpu_count": 1])
      .containerLaunch(service: "app", index: 2, name: "demo-app-2")
    let config = try nativeConfiguration(launch)
    let attachment = try #require(config.networks.first)
    #expect(attachment.network == "default")
    #expect(attachment.options.hostname == "demo-app-2.test.")
    #expect(attachment.options.aliases == ["api.test."])
    #expect(attachment.options.mtu == 1400)
    #expect(config.sysctls["kernel.hostname"] == "worker")
    #expect(config.initProcess.environment.contains("HOSTNAME=worker"))
    #expect(config.resources.cpus == 1 && config.resources.cpuOverhead == 0)
  }

  @Test func keepsGuestNamesSeparateFromResolverAndAttachmentNames() throws {
    let launch = try makeEngine([
      "hostname": "node.dev", "domainname": "example.org", "network_mode": "none",
      "environment": ["HOSTNAME": "override"], "read_only": true,
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    let config = try nativeConfiguration(launch)
    #expect(config.sysctls["kernel.hostname"] == "node.dev")
    #expect(config.sysctls["kernel.domainname"] == "example.org")
    #expect(
      config.initProcess.environment.filter { $0.hasPrefix("HOSTNAME=") } == ["HOSTNAME=override"])
    #expect(launch.resources.attachmentNames.isEmpty)
    #expect(!launch.arguments.contains("--dns-domain"))
    #expect(launch.files.contains { $0.contents == Data("node.dev\n".utf8) })
  }

  @Test func domainAlonePreservesTheNativeHostname() throws {
    let launch = try makeEngine(["domainname": "example.test"])
      .containerLaunch(service: "app", index: 1, name: "node.local")
    let config = try nativeConfiguration(launch)
    #expect(config.sysctls["kernel.hostname"] == nil)
    #expect(config.sysctls["kernel.domainname"] == "example.test")
    #expect(config.initProcess.environment.contains("HOSTNAME=node"))
    #expect(values("--dns-search", in: launch.arguments).isEmpty)
  }

  @Test func exportsTheKernelHostnameUnlessTheWorkloadOverridesOrRemovesIt() throws {
    let service: Value = ["network_mode": "none"]
    let ordinary = try makeEngine(service).containerLaunch(
      service: "app", index: 1, name: "front.example")
    #expect(values("--env", in: ordinary.arguments) == ["HOSTNAME=front"])
    let removed = try makeEngine(["environment": ["HOSTNAME": .null]])
      .containerLaunch(service: "app", index: 1, name: "front.example")
    let config = try nativeConfiguration(removed)
    #expect(!config.initProcess.environment.contains { $0.hasPrefix("HOSTNAME=") })
    let options = try Options.parse(["run", "-e", "HOSTNAME=override", "app"])
    let override = try makeEngine(service, options: options)
      .containerLaunch(service: "app", index: 1, name: "front.example", oneOff: true)
    #expect(values("--env", in: override.arguments) == ["HOSTNAME=override"])
  }

  @Test(
    arguments: [
      ["mem_limit": "269037568"],
      ["deploy": ["resources": ["limits": ["memory": "269037568"]]]],
    ] as [Value])
  func preservesMemoryLimitsBetweenWholeMiB(_ settings: Value) throws {
    let launch = try makeEngine(settings)
      .containerLaunch(service: "app", index: 1, name: "demo-app-1")
    let config = try nativeConfiguration(launch)
    #expect(config.resources.memoryInBytes == 269_037_568)
  }

  @Test func nativeLaunchPreservesExactCaseAndRemovalsWithProxyDefaults() throws {
    let proxy = "http://proxy.invalid"
    let launch = try makeEngine(["environment": ["HTTP_PROXY": .null, "HTTPS_PROXY": ""]])
      .containerLaunch(service: "app", index: 1, name: "proxy-app")
    let provider = ProviderEnvironment(values: ["FTP_PROXY": "provider\nsecond"])
    let resolved = launch.environment.flags(
      for: provider,
      proxyDefaults: [
        "HTTP_PROXY": proxy, "http_proxy": proxy, "HTTPS_PROXY": proxy, "FTP_PROXY": proxy,
      ])
    #expect(resolved.hasRemovals)
    #expect(
      resolved.proxies == ["http_proxy": proxy, "HTTPS_PROXY": "", "FTP_PROXY": "provider\nsecond"])
    let prepared = try LaunchCommand(
      arguments: ["__create", "--name", "proxy-app"] + resolved.flags + ["busybox"],
      proxies: resolved.proxies
    ).prepare()
    defer { prepared.close() }
    let request = try NativeLaunch.parse(Array(prepared.arguments.dropFirst()))
    let image = ImageDescription(
      reference: request.image,
      descriptor: .init(
        mediaType: "application/vnd.oci.image.manifest.v1+json",
        digest: "sha256:" + String(repeating: "1", count: 64), size: 100))
    let process = try ContainerAPIClient.Parser.process(
      arguments: [], processFlags: request.process, managementFlags: request.management,
      config: ImageConfig(
        env: ["HTTP_PROXY=image", "HTTPS_PROXY=image", "FTP_PROXY=image"], entrypoint: ["/bin/true"]
      ))
    var config = ContainerConfiguration(id: "proxy-app", image: image, process: process)
    try request.configure(&config)
    let environment = Set(config.initProcess.environment)
    #expect(!environment.contains { $0.hasPrefix("HTTP_PROXY=") })
    #expect(environment.contains("HTTPS_PROXY="))
    #expect(environment.contains("FTP_PROXY=provider\nsecond"))
    #expect(environment.contains("http_proxy=\(proxy)"))
  }

  @Test func removesImageVariablesWithoutDroppingEmptyValuesOrChangingArguments() throws {
    let launch = try makeEngine([
      "environment": ["STALE": .null, "EMPTY": "", "NEW": "a=b"],
      "command": ["--hostname", "literal", "--", "", "two words"],
    ]).containerLaunch(service: "app", index: 1, name: "demo-app-1")
    let process = try nativeConfiguration(launch).initProcess
    #expect(
      process.environment.sorted() == ["EMPTY=", "HOSTNAME=demo-app-1", "KEEP=value", "NEW=a=b"])
    #expect(process.executable == "/app")
    #expect(process.arguments == ["--hostname", "literal", "--", "", "two words"])
  }

  @Test func importsObservedBindAndVolumeMountsFromAStandaloneContainer() throws {
    let peer = try ContainerRecord([
      "id": "another", "status": ["state": "running"],
      "configuration": [
        "mounts": [
          [
            "source": "/etc", "destination": "/readme", "options": ["ro"],
            "type": ["virtiofs": [:]],
          ],
          ["destination": "/data", "options": [], "type": ["volume": ["name": "external_data"]]],
        ]
      ],
    ])
    let service: Value = ["volumes_from": ["container:another:ro"]]
    let launch = try makeEngine(service).containerLaunch(
      service: "app", index: 1, name: "demo-app-1", inventory: [peer])
    #expect(values("--volume", in: launch.arguments) == ["/etc:/readme:ro"])
    #expect(
      values("--mount", in: launch.arguments) == [
        "type=volume,target=/data,source=external_data,readonly"
      ])
    #expect(launch.resources.volumes == ["external_data": .readOnly])

    #expect(throws: ComposeError.self) {
      try makeEngine(service).containerLaunch(
        service: "app", index: 1, name: "demo-app-1", inventory: [])
    }
  }

  @Test func automaticPortBindingsUseDistinctHostPorts() throws {
    let service: Value = [
      "ports": [
        ["target": 80, "host_ip": "127.0.0.1"], ["target": 81, "published": "0"],
        ["target": 82, "published": "40000-41000", "protocol": "udp"],
      ]
    ]
    let argv = try makeEngine(service).containerLaunch(service: "app", index: 1, name: "demo-app-1")
      .arguments
    let published = values("--publish", in: argv)
    try #require(published.count == 3)
    #expect(published[0].hasPrefix("127.0.0.1:"))
    #expect(published[0].hasSuffix(":80/tcp"))
    #expect(published[1].hasSuffix(":81/tcp"))
    #expect(published[2].hasSuffix(":82/udp"))
    let numbers = published.compactMap {
      $0.split(separator: ":").dropLast().last.flatMap { UInt16($0) }
    }
    try #require(numbers.count == 3)
    #expect(numbers[0] > 0 && numbers[1] > 0 && numbers[0] != numbers[1])
    #expect((40000...41000).contains(numbers[2]))
  }

  @Test func reservesFixedPortsBeforeAllocatingFromARange() throws {
    let engine = makeEngine([
      "ports": [
        ["target": 80, "published": "40000-41000", "host_ip": "127.0.0.1"],
        ["target": 81, "published": "40000", "host_ip": "127.0.0.1"],
      ]
    ])
    let launch = try engine.containerLaunch(service: "app", index: 1, name: "demo-app-1")
    let values = values("--publish", in: launch.arguments)
    try #require(values.count == 2)
    #expect(values[1] == "127.0.0.1:40000:81/tcp")
    let allocated = try #require(
      values[0].split(separator: ":").dropFirst().first.flatMap {
        UInt16($0)
      })
    #expect((40001...41000).contains(allocated))
    #expect(values[0] == "127.0.0.1:\(allocated):80/tcp")
  }

  @Test func groupsAdjacentFixedPortsIntoOneAppleRange() throws {
    let ports = (0...64).map { offset -> Value in
      ["target": .int(8000 + offset), "published": .string(String(45000 + offset))]
    }
    let engine = makeEngine(["ports": .array(ports)])
    let launch = try engine.containerLaunch(service: "app", index: 1, name: "demo-app-1")
    #expect(values("--publish", in: launch.arguments) == ["45000-45064:8000-8064/tcp"])
    #expect(launch.resources.ports.count == 65)
  }

  @Test func rejectsIPv6ForwardingBeforeLaunch() throws {
    let engine = makeEngine([
      "ports": [["target": 80, "published": "8080", "host_ip": "::1"]]
    ])
    #expect(throws: ComposeError.self) {
      try engine.containerLaunch(service: "app", index: 1, name: "demo-app-1")
    }
  }

  @Test func noNetworkDisablesGuestDNS() throws {
    let argv = try makeEngine(["network_mode": "none"]).containerLaunch(
      service: "app", index: 1, name: "demo-app-1"
    ).arguments
    #expect(values("--network", in: argv) == ["none"])
    #expect(argv.contains("--no-dns"))
    #expect(values("--dns-search", in: argv).isEmpty)
  }

  private func nativeConfiguration(_ launch: ContainerLaunch, groups: Data = Data()) throws
    -> ContainerConfiguration
  {
    let args = launch.arguments
    let action = try #require(args.first.flatMap(NativeCommand.init(rawValue:)))
    #expect(action.command == (launch.oneOff ? "run" : "create"))
    let request = try NativeLaunch.parse(Array(args.dropFirst()))
    let id = try #require(request.management.name)
    let image = ImageDescription(
      reference: request.image,
      descriptor: .init(
        mediaType: "application/vnd.oci.image.manifest.v1+json",
        digest: "sha256:" + String(repeating: "1", count: 64), size: 100))
    let process = try ContainerAPIClient.Parser.process(
      arguments: request.arguments, processFlags: request.process,
      managementFlags: request.management,
      config: ImageConfig(env: ["STALE=old", "EMPTY=old", "KEEP=value"], entrypoint: ["/app"]))
    var config = ContainerConfiguration(id: id, image: image, process: process)
    config.resources.cpus = Int(request.resource.cpus ?? 1)
    config.networks = [
      .init(
        network: "default",
        options: .init(
          hostname: "\(id).test.", mtu: 1400, aliases: ["api.test."]))
    ]
    try request.configure(&config, groups: groups)
    return try JSONDecoder().decode(ContainerConfiguration.self, from: JSONEncoder().encode(config))
  }

  private func makeEngine(
    _ service: Value, root: Object = [:], options: Options = Options(command: "create"),
    extraServices: Object = [:]
  ) -> Engine {
    var model = root
    var fields = service.object
    if fields["image"] == nil { fields["image"] = "busybox" }
    var services = extraServices
    services["app"] = .object(fields)
    model["services"] = .object(services)
    let project = Project(
      name: "demo", directory: URL(fileURLWithPath: "/tmp/demo"), files: ["/tmp/demo/compose.yaml"],
      model: .object(model), environment: ["HOST_VALUE": "host"])
    return Engine(project: project, options: options, cli: AppleCLI(dryRun: true))
  }

  private func values(_ flag: String, in argv: [String]) -> [String] {
    zip(argv, argv.dropFirst()).compactMap { $0 == flag ? $1 : nil }
  }
}
