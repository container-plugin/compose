import Darwin
import Foundation

extension Engine {
  func warnIgnoredSwarmSettings(for service: String) {
    let fields = CreateArguments.ignoredSwarmFields(project.services[service]?["deploy"] ?? .null)
    guard !fields.isEmpty else { return }
    let message = "Ignoring Swarm settings: " + fields.joined(separator: ", ")
    cli.progressWarning(
      "service \(service): \(message)", resource: .service(service), text: message)
  }

  func containerLaunch(
    service: String, index: Int, name: String, oneOff: Bool = false, command: [String]? = nil,
    publications: [PortBinding]? = nil, existing: ContainerRecord? = nil,
    anonymousVolumes: Set<String> = [], initStep: Int? = nil,
    volumeSources: Set<String> = [], inventory: [ContainerRecord]? = nil,
    exportedMounts: [String: [InheritedVolume]] = [:],
    renewAnonymous: Bool = false, imageDefaults: ImageLaunchDefaults = ImageLaunchDefaults()
  ) throws -> ContainerLaunch {
    guard let config = project.services[service] else {
      throw ComposeError("no such service: \(service)")
    }
    var plan = CreateArguments(
      engine: self, service: service, config: config, index: index, name: name, oneOff: oneOff,
      publications: publications, existing: existing, anonymousVolumes: anonymousVolumes,
      initStep: initStep, volumeSources: volumeSources, inventory: inventory,
      exportedMounts: exportedMounts, renewAnonymous: renewAnonymous
    )
    return try plan.build(command: command, imageDefaults: imageDefaults)
  }
}

struct CreateArguments {
  let engine: Engine
  let service: String
  let config: Value
  let index: Int
  let name: String
  let oneOff: Bool
  let publications: [PortBinding]?
  let existing: ContainerRecord?
  let anonymousVolumes: Set<String>
  let initStep: Int?
  let volumeSources: Set<String>
  let inventory: [ContainerRecord]?
  let exportedMounts: [String: [InheritedVolume]]
  let renewAnonymous: Bool
  var resources = LaunchResources()
  var files: [RuntimeFile] = []
  var imageMounts: [ImageMount] = []
  var hosts: ServiceHosts?
  var modelRelay: ModelRelay?
  var argv: [String] = []
  var needsAPI = false
  var volumeInheritanceHash: String?
  var volumeExports: [InheritedVolume] = []
  var volumeCopies: [VolumeInitialization.Mount] = []
  var newAnonymousVolumes: [AnonymousVolume] = []
  var bindDirectories: [String] = []
  var bindFileMirrors: [BindFileMirror] = []
  var replacedAnonymousVolumes = Set<String>()
  var fileSnapshotChanged = false

  var project: Project { engine.project }
  var options: Options { engine.options }

  mutating func build(command: [String]?, imageDefaults: ImageLaunchDefaults) throws
    -> ContainerLaunch
  {
    guard name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]{1,62}/#) != nil else {
      throw invalid(
        "invalid Apple container name '\(name)'. Use 2 to 63 letters, digits, dots, underscores or hyphens"
      )
    }
    try checkFields(config, allowing: Self.serviceFields)
    if !config["models"].object.isEmpty, let route = project.modelRunnerEndpoint?.route {
      modelRelay = try ModelRelay(project: project.name, consumer: name, route: route)
    }
    if !oneOff {
      let settings = try ServiceSettings(config, project: project, service: service)
      files.append(try settings.file(in: project, id: name))
    }

    let attachedRun = oneOff && options.command != "__schedule" && !options.has("detach")
    argv = [attachedRun ? "run" : "create", "--name", name]
    if attachedRun, options.has("rm") { argv.append("--rm") }
    if attachedRun {
      let progress = options.has("quiet") ? ProgressMode.quiet : engine.cli.progressMode
      if let mode = progress.appleProgress { add("--progress", mode) }
    }
    try addLabels()
    let environment = try launchEnvironment(imageDefaults)
    try addProcessFlags()
    try addResourceFlags()
    try addSysctlFlags()
    try addNetworkFlags()
    try addMountFlags(imageVolumes: imageDefaults.volumes)
    try addPublishFlags()

    let image = project.imageName(service)
    guard !image.isEmpty, !image.hasPrefix("-") else { throw invalid("invalid image reference") }
    let (processArgs, imageDefault) = try addEntrypoint(command: command)
    argv.append(image)
    argv.append(contentsOf: processArgs)
    guard !argv.contains(where: { $0.utf8.contains(0) }) else {
      throw invalid("container arguments cannot contain a NUL character")
    }
    let inheritedEntrypoint = imageDefault.map {
      InheritedEntrypoint(service: service, image: image, platform: platform, source: $0)
    }
    return ContainerLaunch(
      baseArguments: argv, needsAPI: needsAPI, environment: environment, oneOff: oneOff,
      resources: resources,
      files: files,
      volumeInitialization: try VolumeInitialization(
        mounts: volumeCopies, service: service, project: project, options: options),
      imageMounts: imageMounts, hosts: hosts, modelRelay: modelRelay,
      inheritedEntrypoint: inheritedEntrypoint,
      volumeInheritanceHash: volumeInheritanceHash, volumeExports: volumeExports,
      newAnonymousVolumes: newAnonymousVolumes, bindDirectories: bindDirectories,
      bindFileMirrors: bindFileMirrors,
      replacedAnonymousVolumes: replacedAnonymousVolumes,
      fileSnapshotChanged: fileSnapshotChanged)
  }

  mutating func add(_ flag: String, _ value: String) {
    if value.hasPrefix("-") {
      argv.append("\(flag)=\(value)")
    } else {
      argv.append(contentsOf: [flag, value])
    }
  }

  func invalid(_ message: String) -> ComposeError { ComposeError("service \(service): \(message)") }

  func unsupported(_ field: String, detail: String = "") -> ComposeError {
    let context = detail.isEmpty ? "" : " (\(detail))"
    return invalid("Apple container 1.8 does not support \(field)\(context)")
  }

  func checkFields(_ value: Value, allowing fields: Set<String>, prefix: String = "") throws {
    if let key = Self.configuredFields(value).first(where: { !fields.contains($0) }) {
      throw unsupported(prefix + key)
    }
  }

  private static func configuredFields(_ value: Value) -> [String] {
    value.object.keys.sorted().filter { key in
      let field = value[key]
      return !key.hasPrefix("x-") && field != .null && field != .array([]) && field != .object([:])
    }
  }

  private static let swarmDeployFields: Set<String> = [
    "endpoint_mode", "labels", "mode", "rollback_config", "update_config",
  ]
  private static let swarmPlacementFields: Set<String> = [
    "constraints", "max_replicas_per_node", "preferences",
  ]
  private static let swarmReservationFields: Set<String> = ["cpus"]

  static func ignoredSwarmFields(_ deploy: Value) -> [String] {
    [
      ("deploy", deploy, swarmDeployFields),
      ("deploy.placement", deploy["placement"], swarmPlacementFields),
      (
        "deploy.resources.reservations", deploy["resources"]["reservations"], swarmReservationFields
      ),
    ].flatMap { prefix, value, fields in
      configuredFields(value).filter { fields.contains($0) }.map { "\(prefix).\($0)" }
    }.sorted()
  }

  private static let serviceFields: Set<String> = [
    "attach", "blkio_config", "build", "cap_add", "cap_drop", "cgroup", "command", "configs",
    "container_name",
    "cpu_count", "cpu_period", "cpu_quota", "cpu_shares", "cpus",
    "depends_on", "deploy", "develop", "dns", "dns_opt", "dns_search", "domainname", "entrypoint",
    "env_file", "environment", "expose", "external_links", "extra_hosts", "group_add",
    "healthcheck", "hostname", "image", "init", "ipc", "isolation", "label_file", "labels", "links",
    "logging",
    "log_driver",
    "log_opt", "mac_address", "mem_limit", "mem_swappiness", "memswap_limit",
    "models", "network_mode",
    "networks", "pids_limit", "platform", "ports", "post_start", "pre_start", "pre_stop",
    "privileged",
    "profiles", "pull_policy", "pull_refresh_after", "read_only",
    "restart", "runtime",
    "scale", "secrets", "security_opt", "shm_size", "stdin_open", "stop_grace_period",
    "stop_signal", "storage_opt", "sysctls",
    "tmpfs",
    "tty", "ulimits", "umask", "user", "userns_mode",
    "volumes", "volumes_from", "working_dir",
  ]

  private mutating func addLabels() throws {
    var labels = config["labels"].object.compactMapValues(\.string)
    if oneOff { labels.merge(options.runLabels) { _, override in override } }
    for key in labels.keys where key.hasPrefix("com.docker.compose.") {
      throw invalid("label '\(key)' uses the reserved com.docker.compose prefix")
    }
    labels[Label.project] = project.name
    labels[Label.service] = service
    labels[Label.number] = String(index)
    labels[Label.oneOff] = oneOff ? "True" : "False"
    let exposed = config["expose"].strings
    if !exposed.isEmpty { labels[Label.exposedPorts] = exposed.joined(separator: ",") }
    if options.command == "__schedule" { labels[Label.job] = service }
    if let initStep {
      labels[Label.hook] = "pre_start"
      labels[Label.hookIndex] = String(initStep)
    }
    labels[Label.hash] = try project.serviceHash(service)
    labels[Label.modelEndpoint] = project.modelEndpointHash(service)
    labels[Label.modelRelay] = modelRelay?.id
    var dependencies = config["depends_on"].object
    if options.has("no-deps"), !options.arguments.isEmpty {
      let selected = Set(options.serviceTargets)
      dependencies = dependencies.filter { selected.contains($0.key) }
    }
    labels[Label.dependencies] = dependencies.sorted(by: { $0.key < $1.key }).map { name, rule in
      let condition = rule["condition"].string ?? "service_started"
      return "\(name):\(condition):\(rule["restart"].bool == true)"
    }.joined(separator: ",")
    labels[Label.version] = Compose.version
    let providers = dependencies.keys.filter(project.hasProvider).sorted()
    if !providers.isEmpty { labels[Label.providerDependencies] = providers.joined(separator: ",") }
    labels[Label.workingDir] = project.directory.path
    labels[Label.configFiles] = project.configFiles.joined(separator: ",")
    let stop = try ContainerStopSettings(config)
    labels[Label.stopTimeout] = String(stop.seconds)
    labels[Label.stopSignal] = stop.signal
    for (key, value) in labels.sorted(by: { $0.key < $1.key }) {
      guard !key.isEmpty, !key.contains("=") else {
        throw invalid("Apple container labels require a nonempty key without '='")
      }
      if value.contains("=") { needsAPI = true }
      add("--label", "\(key)=\(value)")
    }
  }

  private func launchEnvironment(_ image: ImageLaunchDefaults) throws -> LaunchEnvironment {
    var environment = config["environment"].object.mapValues(\.string)
    for (key, value) in try project.modelEnvironment(for: config) {
      environment[key] = value
    }
    var overrides: [String: String] = [:]
    if oneOff {
      for pair in options.values("env") {
        let (key, value) = Self.assignment(pair)
        guard !key.isEmpty else { throw invalid("environment variable name cannot be empty") }
        overrides[key] = value ?? project.environment[key]
      }
      for path in options.values("env-from-file") {
        let url = URL(fileURLWithPath: absolutePath(path, relativeTo: .currentDirectory()))
        let file = try DotEnv.load(url, environment: overrides)
        overrides.merge(file) { current, _ in current }
      }
    }
    for (key, value) in environment.merging(
      overrides.mapValues(Optional.some), uniquingKeysWith: { _, newer in newer })
    {
      guard !key.isEmpty, !key.contains("=") else {
        throw invalid("invalid environment variable name '\(key)'")
      }
      guard !key.utf8.contains(0), value?.utf8.contains(0) != true else {
        throw invalid("container arguments cannot contain a NUL character")
      }
    }
    let hostname =
      config["hostname"].string.flatMap { $0.isEmpty ? nil : $0 }
      ?? ServiceHosts.guestHostname(for: name)
    return LaunchEnvironment(
      position: argv.count, configured: environment, overrides: overrides,
      defaultHostname: usesLinuxRuntime && !image.definesHostname ? hostname : nil)
  }

  private mutating func addProcessFlags() throws {
    try addSecurityFlags()
    if !config["umask"].isNull, config["umask"].int != 0o022 || !usesLinuxRuntime {
      throw unsupported("umask", detail: "the Apple Linux runtime uses the default mask 022")
    }
    if config["read_only"].bool == true { argv.append("--read-only") }
    if config["init"].bool == true { argv.append("--init") }

    let manual = oneOff && options.command != "__schedule"
    let terminal = manual ? options.runTerminal : config["tty"].bool == true
    if terminal { argv.append("--tty") }
    if manual ? options.runInput != .closed : !oneOff && config["stdin_open"].bool == true {
      argv.append("--interactive")
    }

    let user = processValue("user", flag: "user")
    if let user { add("--user", user) }
    if let workingDirectory = processValue("working_dir", flag: "workdir") {
      guard workingDirectory.hasPrefix("/") else {
        throw invalid("working_dir must be an absolute container path")
      }
      add("--workdir", workingDirectory)
    }

    try addGroups(user: user)

    if let platform {
      guard platform.wholeMatch(of: #/linux/[a-z0-9_]+(?:/[a-z0-9_.-]+)?/#) != nil else {
        throw unsupported("platform", detail: platform)
      }
      add("--platform", platform)
    }
    if let runtime {
      add("--runtime", runtime)
    }

    var capabilities: [String: Set<String>] = [:]
    for (field, option) in [("cap_add", "cap-add"), ("cap_drop", "cap-drop")] {
      capabilities[option] = Set(try config[field].strings.map(capability))
    }
    if oneOff {
      for (option, inverse) in [("cap-add", "cap-drop"), ("cap-drop", "cap-add")] {
        let names = try options.values(option).map(capability)
        capabilities[option, default: []].formUnion(names)
        capabilities[inverse, default: []].subtract(names)
      }
    }
    let added = capabilities["cap-add", default: []]
    if !added.contains("ALL") {
      // Docker applies individual additions after drops. Apple applies drops last.
      capabilities["cap-drop", default: []].subtract(added)
    }
    for option in ["cap-add", "cap-drop"] {
      for name in capabilities[option, default: []].sorted() { add("--\(option)", name) }
    }

    for (name, val) in config["ulimits"].object.sorted(by: { $0.key < $1.key }) {
      guard Self.ulimits.contains(name) else { throw unsupported("ulimits.\(name)") }
      let soft = try limit(val.string ?? val["soft"].string, name: name)
      let hard = try limit(val.string ?? val["hard"].string, name: name)
      guard soft <= hard else { throw invalid("ulimits.\(name) soft limit exceeds its hard limit") }
      let lower = soft == .max ? "unlimited" : String(soft)
      let upper = hard == .max ? "unlimited" : String(hard)
      add("--ulimit", "\(name)=\(lower):\(upper)")
    }
  }

  private func processValue(_ field: String, flag: String) -> String? {
    [oneOff ? options.value(flag) : nil, config[field].string]
      .compactMap { $0 }.first { !$0.isEmpty }
  }

  private mutating func addGroups(user: String?) throws {
    let primary = user?.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      .dropFirst().first.map(String.init)
    var groups = Set<UInt32>()
    var names = Set<String>()
    for group in config["group_add"].strings {
      if let gid = UInt32(group), gid != .max {
        if usesLinuxRuntime, let primary, UInt32(primary) == gid { continue }
        groups.insert(gid)
      } else {
        guard usesLinuxRuntime, !group.isEmpty, !group.hasPrefix("#"),
          !group.contains(where: { $0 == ":" || $0.isWhitespace || $0.isNewline }),
          group.wholeMatch(of: #/[+-]?[0-9]+/#) == nil
        else { throw invalid("invalid group_add entry for this runtime") }
        if group != primary { names.insert(group) }
      }
    }
    guard !groups.isEmpty || !names.isEmpty else { return }
    if names.isEmpty, user == nil, groups.count == 1, let gid = groups.first {
      add("--gid", String(gid))
      return
    }
    guard usesLinuxRuntime else {
      throw unsupported("group_add", detail: "requires the Apple Linux runtime")
    }
    needsAPI = true
    for gid in groups.sorted() { add("--group-add", String(gid)) }
    for group in names.sorted() { add("--group-name", group) }
  }

  private mutating func addSecurityFlags() throws {
    if config["privileged"].bool == true { throw unsupported("privileged") }
    for field in ["cgroup", "ipc"] {
      if let mode = config[field].string, !mode.isEmpty, mode != "private" || !usesLinuxRuntime {
        throw unsupported(field, detail: mode)
      }
    }
    if let mode = config["userns_mode"].string, !mode.isEmpty, mode != "host" || !usesLinuxRuntime {
      throw unsupported("userns_mode", detail: mode)
    }
    if let isolation = config["isolation"].string, !isolation.isEmpty,
      isolation.lowercased() != "default"
    {
      throw unsupported("isolation", detail: isolation)
    }
    for option in Set(config["security_opt"].strings).sorted() {
      guard usesLinuxRuntime else { throw unsupported("security_opt", detail: option) }
      if option == "systempaths=unconfined" {
        add("--masked-path", "NONE")
        add("--read-only-path", "NONE")
        continue
      }
      let separator: Character = option.contains("=") ? "=" : ":"
      let fields = option.split(
        separator: separator, maxSplits: 1, omittingEmptySubsequences: false)
      guard fields.count == 2 else { throw unsupported("security_opt", detail: option) }
      switch (fields[0], fields[1]) {
      case ("no-new-privileges", let value) where parseComposeBoolean(String(value)) == false:
        continue
      case ("seccomp", "unconfined"), ("apparmor", "unconfined"), ("label", "disable"):
        continue
      default:
        throw unsupported("security_opt", detail: option)
      }
    }
  }

  private var runtime: String? {
    config["runtime"].string.flatMap { $0.isEmpty ? nil : $0 }
  }

  var usesLinuxRuntime: Bool {
    runtime == nil || runtime == "container-runtime-linux"
  }

  // Boot arguments are applied before the guest starts. Unrecognized kernel keys can
  // be ignored without failing startup, so only pass settings verified in the guest.
  private static let bootSysctls: [String: ClosedRange<UInt32>] = [
    "net.core.somaxconn": 0...UInt32(Int32.max),
    "net.ipv4.conf.all.rp_filter": 0...2,
    "net.ipv4.conf.all.src_valid_mark": 0...1,
    "net.ipv4.conf.default.rp_filter": 0...2,
    "net.ipv4.conf.default.src_valid_mark": 0...1,
    "net.ipv4.ip_default_ttl": 1...255,
    "net.ipv4.ip_forward": 0...1,
    unprivilegedPortStartKey: 0...65535,
    "net.ipv4.tcp_abort_on_overflow": 0...1,
    "net.ipv4.tcp_base_mss": 1...65535,
    "net.ipv4.tcp_dsack": 0...1,
    "net.ipv4.tcp_early_retrans": 0...4,
    "net.ipv4.tcp_ecn": 0...2,
    "net.ipv4.tcp_ecn_fallback": 0...1,
    "net.ipv4.tcp_fastopen": 0...3,
    "net.ipv4.tcp_fin_timeout": 0...32767,
    "net.ipv4.tcp_frto": 0...2,
    "net.ipv4.tcp_keepalive_intvl": 1...32767,
    "net.ipv4.tcp_keepalive_probes": 1...127,
    "net.ipv4.tcp_keepalive_time": 1...32767,
    "net.ipv4.tcp_max_orphans": 0...UInt32(Int32.max),
    "net.ipv4.tcp_max_reordering": 1...5000,
    "net.ipv4.tcp_max_syn_backlog": 0...UInt32(Int32.max),
    "net.ipv4.tcp_max_tw_buckets": 0...UInt32(Int32.max),
    "net.ipv4.tcp_moderate_rcvbuf": 0...1,
    "net.ipv4.tcp_mtu_probing": 0...2,
    "net.ipv4.tcp_no_metrics_save": 0...1,
    "net.ipv4.tcp_notsent_lowat": 0...UInt32.max,
    "net.ipv4.tcp_orphan_retries": 0...255,
    "net.ipv4.tcp_reordering": 1...100,
    "net.ipv4.tcp_retries1": 0...255,
    "net.ipv4.tcp_retries2": 0...255,
    "net.ipv4.tcp_rfc1337": 0...1,
    "net.ipv4.tcp_sack": 0...1,
    "net.ipv4.tcp_slow_start_after_idle": 0...1,
    "net.ipv4.tcp_syn_retries": 1...127,
    "net.ipv4.tcp_synack_retries": 0...127,
    "net.ipv4.tcp_syncookies": 0...2,
    "net.ipv4.tcp_timestamps": 0...2,
    "net.ipv4.tcp_tw_reuse": 0...2,
    "net.ipv4.tcp_window_scaling": 0...1,
    "net.ipv4.udp_rmem_min": 1...UInt32(Int32.max),
    "net.ipv4.udp_wmem_min": 1...UInt32(Int32.max),
  ]

  private static let localPortRangeKey = "net.ipv4.ip_local_port_range"
  private static let unprivilegedPortStartKey = "net.ipv4.ip_unprivileged_port_start"
  private static let defaultLocalPortRangeStart: UInt32 = 32768
  private static let defaultUnprivilegedPortStart: UInt32 = 1024

  private mutating func addSysctlFlags() throws {
    let settings = config["sysctls"].object
    guard !settings.isEmpty else { return }
    guard usesLinuxRuntime else {
      throw unsupported("sysctls", detail: "requires the Apple Linux runtime")
    }
    var arguments: [(key: String, value: String)] = []
    var native: [NativeSysctl] = []
    var unprivilegedStart = Self.defaultUnprivilegedPortStart
    var localRangeStart = Self.defaultLocalPortRangeStart
    for (key, setting) in settings.sorted(by: { $0.key < $1.key }) {
      if key == Self.localPortRangeKey {
        let ports = try sysctlPortRange(setting.string)
        localRangeStart = ports.lowerBound
        arguments.append((key, "\"\(ports.lowerBound) \(ports.upperBound)\""))
        continue
      }
      guard let range = Self.bootSysctls[key] else {
        do {
          native.append(try NativeSysctl(key: key, value: setting.string))
        } catch {
          throw invalid(error.description)
        }
        continue
      }
      guard let value = canonicalSysctlInteger(setting.string, in: range) else {
        throw invalid(
          "sysctls.\(key) must be a canonical decimal integer from \(range.lowerBound) to \(range.upperBound)"
        )
      }
      if key == Self.unprivilegedPortStartKey { unprivilegedStart = value }
      arguments.append((key, String(value)))
    }
    guard unprivilegedStart <= localRangeStart else {
      throw invalid(
        "sysctls.\(Self.unprivilegedPortStartKey) (\(unprivilegedStart)) must not exceed "
          + "the start of \(Self.localPortRangeKey) (\(localRangeStart))"
      )
    }
    // The kernel checks for overlap after each write, including during boot.
    if unprivilegedStart < Self.defaultUnprivilegedPortStart,
      let rangeIndex = arguments.firstIndex(where: { $0.key == Self.localPortRangeKey }),
      let startIndex = arguments.firstIndex(where: { $0.key == Self.unprivilegedPortStartKey })
    {
      arguments.swapAt(rangeIndex, startIndex)
    }
    do {
      try NativeSysctl.validate(native)
    } catch {
      throw invalid(error.description)
    }
    for (key, value) in arguments {
      add("--kernel-arg", "sysctl.\(key)=\(value)")
    }
    if !native.isEmpty { needsAPI = true }
    for setting in native {
      add("--sysctl", setting.assignment)
    }
  }

  private func sysctlPortRange(_ raw: String?) throws -> ClosedRange<UInt32> {
    let ports = raw?.split(whereSeparator: \.isWhitespace) ?? []
    guard ports.count == 2,
      let lower = canonicalSysctlInteger(String(ports[0]), in: UInt32(1)...65535),
      let upper = canonicalSysctlInteger(String(ports[1]), in: UInt32(1)...65535), lower <= upper
    else {
      throw invalid(
        "sysctls.\(Self.localPortRangeKey) must contain two canonical decimal ports from 1 to 65535 in ascending order"
      )
    }
    return lower...upper
  }

  private func limit(_ value: String?, name: String) throws -> UInt64 {
    if value == "-1" || value?.lowercased() == "unlimited" { return .max }
    guard let value, let number = UInt64(value) else {
      throw invalid("invalid ulimits.\(name) value")
    }
    return number
  }

  private func capability(_ name: String) throws -> String {
    let upper = name.uppercased()
    if upper == "ALL" { return upper }
    let bare = upper.hasPrefix("CAP_") ? String(upper.dropFirst(4)) : upper
    guard Self.capabilities.contains(bare) else {
      throw invalid("unknown Linux capability '\(name)'")
    }
    return "CAP_\(bare)"
  }

  private static let ulimits: Set<String> = [
    "core", "cpu", "data", "fsize", "locks", "memlock", "msgqueue", "nice", "nofile", "nproc",
    "rss", "rtprio",
    "rttime", "sigpending", "stack",
  ]

  private static let capabilities: Set<String> = [
    "AUDIT_CONTROL", "AUDIT_READ", "AUDIT_WRITE", "BLOCK_SUSPEND", "BPF", "CHECKPOINT_RESTORE",
    "CHOWN",
    "DAC_OVERRIDE", "DAC_READ_SEARCH", "FOWNER", "FSETID", "IPC_LOCK", "IPC_OWNER", "KILL", "LEASE",
    "LINUX_IMMUTABLE", "MAC_ADMIN", "MAC_OVERRIDE", "MKNOD", "NET_ADMIN", "NET_BIND_SERVICE",
    "NET_BROADCAST",
    "NET_RAW", "PERFMON", "SETFCAP", "SETGID", "SETPCAP", "SETUID", "SYS_ADMIN", "SYS_BOOT",
    "SYS_CHROOT",
    "SYS_MODULE", "SYS_NICE", "SYS_PACCT", "SYS_PTRACE", "SYS_RAWIO", "SYS_RESOURCE", "SYS_TIME",
    "SYS_TTY_CONFIG",
    "SYSLOG", "WAKE_ALARM",
  ]

  private mutating func addResourceFlags() throws {
    let blockIO = config["blkio_config"]
    try checkFields(blockIO, allowing: ["weight"], prefix: "blkio_config.")
    if !blockIO["weight"].isNull, blockIO["weight"].int != 0 {
      throw unsupported("blkio_config.weight")
    }

    let deploy = config["deploy"]
    try checkFields(
      deploy,
      allowing: Self.swarmDeployFields.union([
        "placement", "replicas", "resources", "restart_policy",
      ]),
      prefix: "deploy.")
    try checkFields(
      deploy["placement"], allowing: Self.swarmPlacementFields,
      prefix: "deploy.placement.")
    let resources = deploy["resources"]
    try checkFields(resources, allowing: ["limits", "reservations"], prefix: "deploy.resources.")
    try checkFields(
      resources["reservations"], allowing: Self.swarmReservationFields,
      prefix: "deploy.resources.reservations.")
    let limits = resources["limits"]
    try checkFields(
      limits, allowing: ["cpus", "memory", "pids"], prefix: "deploy.resources.limits.")
    for (field, value) in [
      ("pids_limit", config["pids_limit"]), ("deploy.resources.limits.pids", limits["pids"]),
    ]
    where !value.isNull && value.int != 0 && (value.int != -1 || !usesLinuxRuntime) {
      throw unsupported(field, detail: "the runtime has no process count limit flag")
    }
    let swappiness = config["mem_swappiness"]
    if !swappiness.isNull, swappiness.int != 0, swappiness.int != -1 || !usesLinuxRuntime {
      throw unsupported("mem_swappiness", detail: "the runtime has no memory swappiness flag")
    }
    if !config["memswap_limit"].isNull {
      let swapLimit = config["memswap_limit"]
      let unset = swapLimit.int == 0 || (try? bytes(swapLimit, field: "memswap_limit")) == 0
      let unlimited = usesLinuxRuntime && swapLimit.int == -1
      guard unset || unlimited else {
        throw unsupported("memswap_limit", detail: "the runtime has no swap limit flag")
      }
    }
    if let key = config["storage_opt"].object.keys.sorted().first {
      throw unsupported(
        "storage_opt.\(key)", detail: "container root filesystem driver options are unavailable")
    }

    try addCPUFlags(limits: limits)

    let memory = try [config["mem_limit"], limits["memory"]].compactMap { value in
      value.isNull ? nil : try bytes(value, field: "memory limit")
    }.filter { $0 > 0 }
    guard Set(memory).count <= 1 else { throw invalid("conflicting memory limits") }
    if let bytes = memory.first {
      guard bytes >= 200 * Self.mib else {
        throw invalid("memory limit must be at least 200 MiB")
      }
      if bytes.isMultiple(of: Self.mib) {
        add("--memory", "\(bytes / Self.mib)M")
      } else {
        needsAPI = true
        add("--memory-bytes", String(bytes))
      }
    }
    if !config["shm_size"].isNull {
      let size = try bytes(config["shm_size"], field: "shm_size")
      if size > 0 { add("--shm-size", String(size)) }
    }
  }

  private mutating func addCPUFlags(limits: Value) throws {
    let shares = config["cpu_shares"]
    if !shares.isNull, shares.int != 0, shares.int != 1024 || !usesLinuxRuntime {
      throw unsupported("cpu_shares", detail: "the runtime uses the default CPU weight")
    }
    let period = config["cpu_period"]
    let quota = config["cpu_quota"]
    let nativePeriod = 100_000
    let hostCPUs = ProcessInfo.processInfo.processorCount
    if !period.isNull, period.int != 0 {
      guard usesLinuxRuntime, period.int == nativePeriod else {
        throw unsupported(
          "cpu_period", detail: "the Apple Linux runtime uses a fixed 100000 microsecond period")
      }
    }
    let cpuValues = [config["cpus"], limits["cpus"]]
    let cpuCounts = try cpuValues.compactMap { value -> Int? in
      guard !value.isNull else { return nil }
      guard let raw = value.string, let count = Double(raw), let exact = Int(exactly: count),
        (0...hostCPUs).contains(exact)
      else {
        throw invalid("cpus must be a whole number within this host's CPU capacity")
      }
      return exact > 0 ? exact : nil
    }
    guard Set(cpuCounts).count <= 1 else { throw invalid("conflicting CPU limits") }
    let requested: Int?
    if !quota.isNull, quota.int != 0 {
      guard usesLinuxRuntime, let amount = quota.int, amount > 0,
        amount % nativePeriod == 0, amount / nativePeriod <= hostCPUs
      else {
        throw unsupported(
          "cpu_quota", detail: "requires a whole number of CPUs at a 100000 microsecond period")
      }
      guard cpuCounts.isEmpty else { throw invalid("cpu_quota conflicts with cpus") }
      requested = amount / nativePeriod
    } else if let count = cpuCounts.first {
      guard period.int == nil || period.int == 0 else {
        throw invalid("cpu_period conflicts with cpus")
      }
      requested = count
    } else {
      requested = nil
    }
    if !config["cpu_count"].isNull, config["cpu_count"].int != 0 {
      guard usesLinuxRuntime, let count = config["cpu_count"].int, count > 0, count <= hostCPUs,
        (requested ?? count) <= count
      else {
        throw invalid("cpu_count must accommodate the CPU quota within the host's CPU capacity")
      }
      needsAPI = true
      add("--cpu-count", String(count))
      add("--cpus", String(requested ?? count))
    } else if let requested {
      add("--cpus", String(requested))
    }
  }

  private static let mib: UInt64 = 1024 * 1024

  func bytes(_ value: Value, field: String) throws -> UInt64 {
    guard let raw = value.string?.trimmingCharacters(in: .whitespaces),
      let match = raw.lowercased().wholeMatch(
        of: #/(?<number>[0-9]+(?:\.[0-9]+)?)\s*(?<unit>[kmgtp]?)(?:i?b)?/#),
      let number = Decimal(string: String(match.number), locale: Locale(identifier: "en_US_POSIX"))
    else { throw invalid("invalid byte size for \(field)") }
    let powers: [Substring: UInt64] = [
      "": 1, "k": 1 << 10, "m": 1 << 20, "g": 1 << 30, "t": 1 << 40, "p": 1 << 50,
    ]
    let decimal = number * Decimal(powers[match.unit] ?? 1)
    guard let result = UInt64(NSDecimalNumber(decimal: decimal).stringValue),
      result <= UInt64(Int64.max)
    else {
      throw invalid("byte size for \(field) is out of range or is not a whole number of bytes")
    }
    return result
  }

  private var platform: String? {
    project.explicitPlatform(for: config)
  }

  private mutating func addEntrypoint(command: [String]?) throws -> (
    arguments: [String], imageDefault: InheritedEntrypoint.Source?
  ) {
    var entrypoint: [String]? = config["entrypoint"].isNull ? nil : config["entrypoint"].strings
    var arguments: [String]? = config["command"].isNull ? nil : config["command"].strings
    let override = oneOff ? options.value("entrypoint") : nil
    if let override {
      entrypoint = try Normalizer.splitCommand(override)
      arguments = []
    }
    if let command, !command.isEmpty { arguments = command }

    if let entrypoint {
      if override != nil, entrypoint.isEmpty, arguments?.isEmpty == true {
        return ([], .command)
      }
      let clearsEntrypoint = entrypoint.isEmpty || entrypoint == [""]
      let executable = clearsEntrypoint ? arguments?.first : entrypoint.first
      guard let executable, !executable.isEmpty else {
        guard clearsEntrypoint else {
          throw invalid("entrypoint executable must not be empty")
        }
        let remedy =
          override == nil
          ? "Set command to an executable." : "Pass an executable after the service name."
        throw invalid("no executable specified for an empty entrypoint. \(remedy)")
      }
      add("--entrypoint", executable)
      let processArguments =
        clearsEntrypoint
        ? Array((arguments ?? []).dropFirst()) : Array(entrypoint.dropFirst()) + (arguments ?? [])
      return (processArguments, nil)
    }
    return (arguments ?? [], arguments?.isEmpty == true ? .entrypoint : nil)
  }

  private static func assignment(_ value: String) -> (String, String?) {
    guard let equals = value.firstIndex(of: "=") else { return (value, nil) }
    return (String(value[..<equals]), String(value[value.index(after: equals)...]))
  }
}
