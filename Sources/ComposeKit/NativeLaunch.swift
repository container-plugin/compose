import ArgumentParser
import ContainerAPIClient
import ContainerResource
import ContainerizationEXT4
import Darwin
import Foundation
import Logging

enum NativeCommand: String {
  case create = "__create"
  case run = "__run"
  case exec = "__exec"
  case cp = "__cp"
  case forwardHookOutput = "__forward_hook_output"

  var command: String { String(rawValue.dropFirst(2)) }

  func perform(_ arguments: [String]) async throws -> Int32 {
    switch self {
    case .forwardHookOutput:
      guard let argument = arguments.first, let owner = pid_t(argument), owner == getppid(),
        owner > 1
      else { return 1 }
      return HookOutput.forward(parent: owner)
    case .cp:
      let copy = try NativeCopy.parse(arguments)
      try await ContainerClient().copyIn(
        id: copy.id, source: copy.source, destination: copy.destination, mode: copy.mode,
        createParents: false)
      return 0
    case .exec:
      return try await NativeExec.parse(arguments).perform()
    case .create, .run:
      return try await NativeLaunch.parse(arguments).perform(start: self == .run)
    }
  }
}

private struct NativeCopy: ParsableArguments {
  @Argument var id: String
  @Argument var source: String
  @Argument var destination: String
  @Argument var mode: UInt32
}

struct NativeLaunch: ParsableArguments {
  @OptionGroup var process: Flags.Process
  @OptionGroup var resource: Flags.Resource
  @OptionGroup var management: Flags.Management
  @OptionGroup var registry: Flags.Registry
  @OptionGroup var imageFetch: Flags.ImageFetch
  @OptionGroup var progress: Flags.Progress
  @Option var unsetEnv: [String] = []
  @Option var proxyEnvironmentFile: String?
  @Option var groupAdd: [UInt32] = []
  @Option var groupName: [String] = []
  @Option var hostname: String?
  @Option var domainname: String?
  @Option var memoryBytes: UInt64?
  @Option var cpuCount: Int?
  @Option var filesystem: [NativeMount] = []
  @Option var sysctl: [NativeSysctl] = []
  @Argument var image: String
  @Argument(parsing: .captureForPassthrough) var arguments: [String] = []

  func validate() throws {
    guard !sysctl.isEmpty else { return }
    guard management.runtime == nil || management.runtime == "container-runtime-linux" else {
      throw ComposeError("sysctls require the Apple Linux runtime")
    }
    try NativeSysctl.validate(sysctl)
  }

  func configure(_ config: inout ContainerConfiguration, groups: Data = Data()) throws {
    for setting in sysctl {
      config.sysctls[setting.key] = setting.value
    }
    for assignment in management.labels {
      let fields = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard fields.count == 2, !fields[0].isEmpty else {
        throw ComposeError("invalid container label")
      }
      config.labels[String(fields[0])] = String(fields[1])
    }
    let proxies: [String: String]
    if let proxyEnvironmentFile {
      let data = try Data(contentsOf: URL(fileURLWithPath: proxyEnvironmentFile))
      proxies = try JSONDecoder().decode([String: String].self, from: data)
    } else {
      proxies = [:]
    }
    let removed = Set(unsetEnv).union(proxies.keys)
    if !removed.isEmpty {
      config.initProcess.environment.removeAll { entry in
        removed.contains(String(entry.prefix { $0 != "=" }))
      }
      config.initProcess.environment += proxies.map { "\($0.key)=\($0.value)" }
    }
    var supplemental = Set(groupAdd)
    if !groupName.isEmpty {
      var missing = Set(groupName)
      for row in groups.split(separator: 0x0a) {
        let fields = row.split(separator: 0x3a, maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4, let name = String(bytes: fields[0], encoding: .utf8),
          missing.contains(name), let gid = UInt32(String(decoding: fields[2], as: UTF8.self)),
          gid != .max
        else { continue }
        supplemental.insert(gid)
        missing.remove(name)
        if missing.isEmpty { break }
      }
      if let name = missing.sorted().first {
        throw ComposeError("group_add: group '\(name)' was not found in the image's /etc/group")
      }
    }
    config.initProcess.supplementalGroups += supplemental.sorted()
    if let cpuCount {
      guard cpuCount >= config.resources.cpus, cpuCount <= ProcessInfo.processInfo.processorCount
      else { throw ComposeError("cpu_count must accommodate the CPU quota on this host") }
      config.resources.cpuOverhead = cpuCount - config.resources.cpus
    }
    if let memoryBytes {
      try ContainerConfiguration.Resources.validate(memoryInBytes: memoryBytes)
      config.resources.memoryInBytes = memoryBytes
    }
    if let hostname { config.sysctls["kernel.hostname"] = hostname }
    if let domainname { config.sysctls["kernel.domainname"] = domainname }
  }

  private func groupDatabase(for config: ContainerConfiguration) async throws -> Data {
    guard !groupName.isEmpty else { return Data() }
    let snapshot = try await ClientImage(description: config.image).getSnapshot(
      platform: config.platform)
    guard case .block(format: "ext4", cache: _, sync: _) = snapshot.type else {
      throw ComposeError("group_add: resolving group names requires an ext4 image")
    }
    let reader = try EXT4.EXT4Reader(blockDevice: .init(snapshot.source))
    let limit = 16 * 1024 * 1024
    do {
      let contents = try reader.readFile(at: "/etc/group", count: limit + 1)
      guard contents.count <= limit else {
        throw ComposeError("group_add: the image's /etc/group exceeds 16 MiB")
      }
      return contents
    } catch EXT4.PathIOError.notFound {
      return Data()
    }
  }

  func perform(start: Bool) async throws -> Int32 {
    guard let id = management.name, ManagedContainer.nameValid(id) else {
      throw ComposeError("invalid Apple container name")
    }
    let log = Logger(label: "container-compose")
    let settings = try await ClientHealthCheck.loadContainerSystemConfig()
    // Image preparation, including pull_policy: never, belongs to Compose.
    _ = try await ClientImage.get(reference: image, containerSystemConfig: settings)
    var flags = management
    flags.labels = []
    let (initial, kernel, initImage) = try await Utility.containerConfigFromFlags(
      id: id, image: image, arguments: arguments, process: process, management: flags,
      resource: resource, registry: registry, imageFetch: imageFetch,
      containerSystemConfig: settings, progressUpdate: { _ in }, log: log)
    var config = initial
    try await configure(&config, groups: groupDatabase(for: initial))
    for mount in filesystem {
      config.mounts.append(try await mount.resolve())
    }
    let client = ContainerClient()
    try await client.create(
      configuration: config, options: ContainerCreateOptions(autoRemove: management.remove),
      kernel: kernel, initImage: initImage)
    guard start else { return 0 }
    let initStep = config.labels[Label.hook] == "pre_start"
    do {
      if initStep && !management.cidfile.isEmpty {
        try RuntimeFile(
          location: URL(fileURLWithPath: management.cidfile), contents: Data(id.utf8), mode: 0o600
        ).install()
      }
      let io = try ProcessIO.create(
        tty: process.tty, interactive: process.interactive, detach: false)
      defer { try? io.close() }
      let task = try await client.bootstrap(id: id, stdio: io.stdio)
      return try await io.handleProcess(process: task, log: log)
    } catch {
      if !initStep, let current = try? await client.get(id: id),
        current.configuration.creationDate == config.creationDate,
        current.configuration.image.digest == config.image.digest
      {
        try? await client.delete(id: id)
      }
      throw error
    }
  }
}
