import ContainerizationOCI
import Foundation

enum AlphaGenerate {
  static func run(_ options: Options) async throws {
    warn("generate command is EXPERIMENTAL")
    guard !options.arguments.isEmpty else {
      throw ComposeError("at least one container must be specified")
    }
    let cli = AppleCLI(options: options)
    let selectors = Set(options.arguments)
    let containers = try cli.inventory().filter {
      selectors.contains($0.id) || selectors.contains("/" + $0.id)
    }
    guard !containers.isEmpty else {
      throw ComposeError(
        "no container(s) found with the following name(s): \(options.arguments.joined(separator: ","))"
      )
    }
    let name = options.value("name") ?? ""
    let format = options.value("format") ?? "yaml"
    let imageStore = try StoredImageConfig(cli: cli)
    var generator = Generator(cli: cli, imageStore: imageStore)
    for container in containers {
      try Task.checkCancellation()
      try generator.add(container)
    }
    guard ["json", "yaml"].contains(format) else {
      throw ComposeError("unsupported format \(TemplatePrintf.quoted(format))")
    }
    let rendered = try generator.render(name: name, json: format == "json")
    print(rendered)
  }
}

private struct Generator {
  let cli: AppleCLI
  let imageStore: StoredImageConfig
  private var replicas: [String: [Object]] = [:]
  private var networks: Object = [:]
  private var volumes: Object = [:]
  private var secrets: Object = [:]

  init(cli: AppleCLI, imageStore: StoredImageConfig) {
    self.cli = cli
    self.imageStore = imageStore
  }

  func render(name: String, json: Bool) throws -> String {
    var services: Object = [:]
    for name in replicas.keys.sorted() {
      if let instances = replicas[name] { services[name] = try service(name, instances: instances) }
    }
    var model: Object = ["services": .object(services)]
    if json || !name.isEmpty { model["name"] = .string(name) }
    for (key, value) in [("networks", networks), ("volumes", volumes), ("secrets", secrets)]
    where !value.isEmpty {
      model[key] = .object(value)
    }
    let escaped = Value.object(model).escapingInterpolation(inKeys: false)
    return try json ? escaped.json(pretty: true) : ComposeYAML.render(escaped)
  }

  private func service(_ name: String, instances: [Object]) throws -> Value {
    guard var service = instances.first else { return [:] }
    service["scale"] = .int(instances.count)
    guard instances.count > 1 else { return .object(service) }

    let shared = instances[0].filter { $0.key != "ports" }
    guard instances.dropFirst().allSatisfy({ $0.filter { $0.key != "ports" } == shared }) else {
      throw ComposeError("cannot generate service for \(name): selected replicas differ")
    }

    let initialPorts = service["ports"]?.array ?? []
    let endpoints = initialPorts.map { Value.object($0.object.filter { $0.key != "published" }) }
    let portsError = ComposeError(
      "cannot generate service for \(name): replica ports cannot be represented as a shared range")
    guard Set(endpoints).count == endpoints.count else { throw portsError }
    var published: [Value: [Int]] = [:]
    for instance in instances {
      let bindings = instance["ports"]?.array ?? []
      let groups = Dictionary(grouping: bindings) {
        Value.object($0.object.filter { $0.key != "published" })
      }
      guard groups.count == endpoints.count else { throw portsError }
      for endpoint in endpoints {
        guard let matches = groups[endpoint], matches.count == 1,
          let port = matches.first?["published"].int
        else { throw portsError }
        published[endpoint, default: []].append(port)
      }
    }

    let merged: [Value] = try endpoints.map { endpoint in
      let ports = (published[endpoint] ?? []).sorted()
      guard let lower = ports.first, let upper = ports.last else { throw portsError }
      var binding = endpoint
      if upper == 0 {
        binding["published"] = "0"
      } else {
        guard lower > 0, Set(ports).count == instances.count, upper - lower + 1 == instances.count
        else { throw portsError }
        binding["published"] = .string("\(lower)-\(upper)")
      }
      return binding
    }
    service["ports"] = merged.isEmpty ? nil : .array(merged)
    return .object(service)
  }

  mutating func add(_ container: ContainerRecord) throws {
    let name = container.service ?? container.id
    let config = container.raw["configuration"]
    guard name.wholeMatch(of: #/[a-zA-Z0-9_.-]+/#) != nil,
      case .string(let image) = config["image"]["reference"], !image.isEmpty,
      case .array(let environment) = config["initProcess"]["environment"],
      case .array(let mounts) = config["mounts"],
      case .array(let bindings) = config["publishedPorts"],
      case .array(let attachments) = config["networks"]
    else { throw metadataError(container, "container configuration") }

    let labels = config["labels"].object.filter {
      !$0.key.hasPrefix("com.docker.compose.") && !$0.key.hasPrefix("desktop.docker.io")
    }
    var service: Object = ["image": .string(image)]
    if !labels.isEmpty { service["labels"] = .object(labels) }

    var variables: Object = [:]
    for entry in environment {
      guard case .string(let assignment) = entry else {
        throw metadataError(container, "environment")
      }
      let parts = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let key = parts.first.map(String.init) ?? ""
      if key == "HOSTNAME", container.labels[Label.generatedHostname] == "true" { continue }
      variables[key] = parts.count == 2 ? .string(String(parts[1])) : .null
    }
    service["environment"] = variables.isEmpty ? nil : .object(variables)
    if let healthcheck = try imageHealthcheck(container) { service["healthcheck"] = healthcheck }

    var serviceNetworks: Object = [:]
    for attachment in attachments {
      guard case .string(let network) = attachment["network"], !network.isEmpty else {
        throw metadataError(container, "network attachment")
      }
      if network == container.labels[Label.modelRelay] { continue }
      if networks[network] == nil {
        let config = try resource("network", named: network)
        switch config["mode"] {
        case "hostOnly": networks[network] = ["internal": true]
        case "nat": networks[network] = [:]
        default: throw metadataError(container, "network mode for \(network)")
        }
      }
      let aliases = attachment["options"]["aliases"]
      guard aliases.isNull || aliases == .array(aliases.strings.map(Value.string)) else {
        throw metadataError(container, "network aliases for \(network)")
      }
      serviceNetworks[network] = aliases.strings.isEmpty ? [:] : ["aliases": aliases]
    }
    if serviceNetworks.isEmpty {
      service["network_mode"] = "none"
    } else {
      service["networks"] = .object(serviceNetworks)
    }

    for mount in mounts { try addMount(mount, container: container, to: &service) }
    for binding in bindings {
      let field = "published port"
      guard case .string(let host) = binding["hostAddress"], !host.isEmpty,
        case .string(let proto) = binding["proto"], ["tcp", "udp"].contains(proto),
        case .int = binding["containerPort"], case .int = binding["hostPort"],
        binding["count"].isNull
          || binding["count"].int.map({ binding["count"] == .int($0) }) == true
      else { throw metadataError(container, field) }
      let ports = OperationPort.expand(binding)
      guard !ports.isEmpty else { throw metadataError(container, field) }
      for port in ports {
        append(
          [
            "target": .int(port.target), "published": .string(String(port.published)),
            "protocol": .string(proto), "host_ip": .string(host),
          ], to: "ports", in: &service)
      }
    }
    replicas[name, default: []].append(service)
  }

  private mutating func addMount(
    _ mount: Value, container: ContainerRecord, to service: inout Object
  )
    throws
  {
    let type = mount["type"]
    if !type["tmpfs"].isNull { return }
    guard type.object.count == 1,
      case .string(let target) = mount["destination"], target.hasPrefix("/"),
      case .string(let source) = mount["source"], source.hasPrefix("/"),
      case .array(let options) = mount["options"],
      options == mount["options"].strings.map(Value.string)
    else { throw metadataError(container, "mount configuration") }
    let mountOptions = Set(mount["options"].strings)
    var volume: Object = ["target": .string(target)]
    if mountOptions.contains("ro") { volume["read_only"] = true }
    if let name = type["volume"]["name"].string {
      let config = try resource("volume", named: name)
      guard config["source"] == .string(source),
        case .string(let driver) = config["driver"], !driver.isEmpty
      else { throw metadataError(container, "named volume \(name)") }
      volumes[name] = driver == "local" ? [:] : ["driver": .string(driver), "name": .string(name)]
      volume["type"] = "volume"
      volume["source"] = .string(name)
    } else if !type["virtiofs"].isNull {
      guard let path = try bindSource(source, target: target, container: container) else { return }
      guard mountOptions.isSubset(of: ["ro", "rw"]),
        !mountOptions.isSuperset(of: ["ro", "rw"])
      else { throw metadataError(container, "bind options at \(target)") }
      let basename = target.split(separator: "/").last.map(String.init) ?? ""
      var isDirectory: ObjCBool = false
      if target.hasPrefix("/run/secrets/"), mountOptions.contains("ro"),
        basename.wholeMatch(of: #/[a-zA-Z0-9_.-]+/#) != nil,
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
        !isDirectory.boolValue
      {
        var key = basename
        var index = 2
        while let previous = secrets[key], previous["file"] != .string(path) {
          key = "\(basename)-\(index)"
          index += 1
        }
        secrets[key] = ["name": .string(key), "file": .string(path)]
        append(["source": .string(key), "target": .string(target)], to: "secrets", in: &service)
        return
      }
      volume["type"] = "bind"
      volume["source"] = .string(path)
    } else {
      throw metadataError(container, "mount type at \(target)")
    }
    append(.object(volume), to: "volumes", in: &service)
  }

  private func bindSource(_ path: String, target: String, container: ContainerRecord) throws
    -> String?
  {
    let runtime = Project.runtimeDirectory
    let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let root = runtime.resolvingSymlinksInPath()
    guard source.pathComponents.starts(with: root.pathComponents) else { return path }
    if let project = container.project, container.configHash != nil {
      let files = Project.runtimeFiles(project: project, id: container.id)
      let hosts = root.appendingPathComponent("hosts/\(digest(project))/\(digest(container.id))")
      let hostname = stagedMountLocation(in: files, key: digest("hostname/" + target))
      if target == "/etc/hosts" && source.path == hosts.path { return nil }
      if target == "/etc/hostname" && source.path == hostname.resolvingSymlinksInPath().path {
        return nil
      }
      if let original = BindFileMirror.original(in: files, target: target, mounted: path) {
        return original.path
      }
    }
    throw metadataError(container, "source for staged mount at \(target)")
  }

  private func resource(_ kind: String, named name: String) throws -> Value {
    let entries = try cli.json([kind, "inspect", "--", name]).array
    guard entries.count == 1, let entry = entries.first, entry["id"] == .string(name),
      entry["configuration"]["name"] == .string(name)
    else { throw ComposeError("cannot verify Apple \(kind) metadata for \(name)") }
    return entry["configuration"]
  }

  private func imageHealthcheck(_ container: ContainerRecord) throws -> Value? {
    let rawPlatform = container.raw["configuration"]["platform"]
    guard let image = container.imageDigest, case .string(let os) = rawPlatform["os"],
      case .string(let arch) = rawPlatform["architecture"], !os.isEmpty, !arch.isEmpty
    else {
      throw metadataError(container, "image digest or platform")
    }
    let check: Value
    do {
      let selected = Platform(
        arch: arch, os: os, variant: rawPlatform["variant"].string)
      let metadata = try imageStore.read(image: image, platform: selected)
      let config = metadata["config"]
      guard case .object = metadata, config.isNull || config == .object(config.object) else {
        throw metadataError(container, "image configuration")
      }
      check = config["Healthcheck"]
    } catch {
      throw metadataError(container, "image configuration")
    }
    guard !check.isNull else { return nil }
    guard case .object = check else { throw metadataError(container, "image healthcheck") }
    var health: Object = [:]
    let test = check["Test"]
    guard test.isNull || test == .array(test.strings.map(Value.string)) else {
      throw metadataError(container, "image healthcheck test")
    }
    if !test.array.isEmpty { health["test"] = test }
    let retries = check["Retries"]
    if !retries.isNull && retries != 0 {
      guard case .int(let value) = retries, value > 0 else {
        throw metadataError(container, "image healthcheck retries")
      }
      health["retries"] = retries
    }
    let normalizer = Normalization(
      path: "image healthcheck", directory: .currentDirectory(),
      options: Options(command: "alpha generate"), environment: [:])
    for (key, field) in [
      ("interval", "Interval"), ("timeout", "Timeout"), ("start_period", "StartPeriod"),
      ("start_interval", "StartInterval"),
    ] {
      let duration = check[field]
      if duration.isNull || duration == 0 { continue }
      guard case .int(let nanos) = duration, nanos != .min else {
        throw metadataError(container, "image healthcheck \(key)")
      }
      health[key] = try normalizer.at(key).duration(.string("\(nanos)ns"))
    }
    return .object(health)
  }

  private func append(_ value: Value, to field: String, in service: inout Object) {
    service[field] = .array((service[field]?.array ?? []) + [value])
  }

  private func metadataError(_ container: ContainerRecord, _ field: String) -> ComposeError {
    ComposeError("cannot generate service for \(container.id): unavailable \(field)")
  }
}
