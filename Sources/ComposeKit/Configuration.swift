import Darwin
import Foundation

extension Options {
  enum ConfigListing: String, CaseIterable {
    case services, volumes, networks, models, hash, profiles, images, variables, environment
  }

  var configListing: ConfigListing? {
    guard command == "config" else { return nil }
    return ConfigListing.allCases.first { listing in
      listing == .hash ? value("hash")?.isEmpty == false : has(listing.rawValue)
    }
  }

  var rendersUninterpolatedModel: Bool {
    let listing = configListing
    return has("no-interpolate")
      && (listing == nil || listing == .services || listing == .variables)
  }

  var listsUnfilteredProject: Bool {
    switch configListing {
    case .services, .networks, .volumes, .models, .hash: true
    default: false
    }
  }

  var configHashSelectors: [String] {
    guard configListing == .hash, let hash = value("hash"), hash != "*" else { return [] }
    return hash.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
  }
}

extension Value {
  func escapingInterpolation(inKeys: Bool) -> Value {
    func escape(_ text: String) -> String { text.replacingOccurrences(of: "$", with: "$$") }
    switch self {
    case .string(let text): return .string(escape(text))
    case .array(let items): return .array(items.map { $0.escapingInterpolation(inKeys: inKeys) })
    case .object(let fields):
      return .object(
        Dictionary(
          uniqueKeysWithValues: fields.map { key, value in
            (inKeys ? escape(key) : key, value.escapingInterpolation(inKeys: inKeys))
          }))
    default: return self
    }
  }
}

extension Engine {
  func renderConfig() async throws {
    if !options.rendersUninterpolatedModel, options.configListing != .variables {
      for name in project.services.keys.sorted() { warnIgnoredSwarmSettings(for: name) }
      for (kind, field, reason) in [
        ("configs", "labels", "config labels only apply to Swarm config objects"),
        ("secrets", "driver_opts", "secret driver options require a Swarm secret driver"),
        ("secrets", "labels", "secret labels only apply to Swarm secret objects"),
      ] {
        for name in project.model[kind].object.keys.sorted()
        where !project.model[kind][name][field].isNull {
          let message = "\(kind).\(name).\(field): \(reason)"
          cli.progressWarning(message, resource: .compose, text: message)
        }
      }
    }
    let lines: [String]
    switch options.configListing {
    case .services:
      lines =
        try options.has("no-interpolate")
        ? project.services.keys.sorted()
        : project.order([], checkConsistency: !options.has("no-consistency"))
    case .profiles: lines = project.profiles
    case .images: lines = listedImages()
    case .networks: lines = project.model["networks"].object.keys.sorted()
    case .volumes: lines = project.model["volumes"].object.keys.sorted()
    case .models:
      lines = project.model["models"].object.values.compactMap {
        guard let reference = $0["model"].string, !reference.isEmpty else { return nil }
        return reference
      }.sorted()
    case .environment:
      if options.has("quiet") { return }
      lines = project.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    case .hash:
      lines = try project.services.keys.sorted().map { key in
        let service = project.model["services"][key]
        let fields = serviceFields(service, yaml: false)
        return "\(key) \(try ConfigHash.compute(fields, environment: project.environment))"
      }
    case .variables:
      try await ConfigVariables.render(options)
      return
    case nil:
      if !options.has("no-consistency") && !options.rendersUninterpolatedModel {
        try project.validateContainerNames()
      }
      let requestedFormat = options.value("format") ?? ""
      let format = requestedFormat.isEmpty ? "yaml" : requestedFormat
      guard ["json", "yaml"].contains(format) else {
        throw ComposeError("config --format expects yaml or json")
      }
      var model = project.model
      if options.has("resolve-image-digests") || options.has("lock-image-digests") {
        model = try await pinImages(in: model, override: options.has("lock-image-digests"))
      }
      if options.has("quiet") { return }
      let output = displayModel(model, yaml: format == "yaml")
      if format == "json" {
        lines = [try output.json(pretty: true)]
      } else {
        lines = [try ComposeYAML.render(output).trimmingCharacters(in: .newlines)]
      }
    }
    let text = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    if options.configListing == nil, let output = options.value("output"), !output.isEmpty {
      if cli.dryRun {
        cli.progressNote("[dry-run] write \(output)", .write, .compose)
      } else {
        try writeConfig(Data(text.utf8), to: output)
      }
    } else {
      FileHandle.standardOutput.write(Data(text.utf8))
    }
  }

  private func writeConfig(_ data: Data, to path: String) throws {
    func failure(_ code: Int32) -> ComposeError {
      ComposeError("cannot write config output '\(path)': \(String(cString: strerror(code)))")
    }
    let irregular = ComposeError("config output '\(path)' must be a regular file")
    var info = stat()
    if stat(path, &info) == 0 {
      guard info.st_mode & S_IFMT == S_IFREG else { throw irregular }
    } else if errno != ENOENT {
      throw failure(errno)
    }

    let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NONBLOCK | O_NOCTTY, 0o666)
    guard fd >= 0 else { throw failure(errno) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard fstat(fd, &info) == 0 else { throw failure(errno) }
    guard info.st_mode & S_IFMT == S_IFREG else { throw irregular }
    guard ftruncate(fd, 0) == 0 else { throw failure(errno) }
    do {
      try handle.write(contentsOf: data)
      try handle.close()
    } catch {
      throw ComposeError("cannot write config output '\(path)': \(error.localizedDescription)")
    }
  }

  private func listedImages() -> [String] {
    var images: [String] = []
    for kind in ["services", "jobs"] {
      for (name, workload) in project.model[kind].object.sorted(by: { $0.key < $1.key }) {
        let image = project.imageName(name, config: workload)
        if workload["provider"].isNull || !workload["image"].isNull || !workload["build"].isNull {
          images.append(image)
        }
        let helpers = workload["pre_start"].array.compactMap { $0["image"].string }
        let mounts = workload["volumes"].array.compactMap {
          $0["type"] == "image" ? $0["source"].string : nil
        }
        images += (helpers + mounts).filter { !$0.isEmpty && $0 != image }
      }
    }
    return images
  }

  private func serviceFields(_ service: Value, yaml: Bool) -> Object {
    var values = service.object
    if yaml {
      for key in ["command", "entrypoint"] where values[key] == .null { values[key] = nil }
      if !options.has("no-interpolate") {
        if var deploy = values["deploy"]?.object {
          for key in ["placement", "resources"] where deploy[key] == [:] { deploy[key] = nil }
          values["deploy"] = .object(deploy)
        }
        if case .array(let rules) = values["develop"]?["watch"] {
          values["develop"]?["watch"] = .array(
            rules.map { rule in
              guard rule["exec"] == ["command": .null] else { return rule }
              var fields = rule.object
              fields["exec"] = nil
              return .object(fields)
            })
        }
      }
      for (key, devices) in service["blkio_config"].object {
        guard case .array(let entries) = devices else { continue }
        values["blkio_config"]?[key] = .array(
          entries.map { entry in
            var device = entry.object
            for key in ["Path", "Weight", "Rate"] {
              if let value = device.removeValue(forKey: key) { device[key.lowercased()] = value }
            }
            return .object(device)
          })
      }
    }
    if case .array(let steps) = values["pre_start"] {
      values["pre_start"] = .array(steps.map { .object(serviceFields($0, yaml: yaml)) })
    }
    if !options.rendersUninterpolatedModel {
      for (policy, field) in [
        ("restart_policy", "condition"), ("update_config", "failure_action"),
        ("rollback_config", "failure_action"),
      ] where values["deploy"]?[policy][field] == "" {
        var fields = values["deploy"]?[policy].object ?? [:]
        fields[field] = nil
        values["deploy"]?[policy] = .object(fields)
      }
      for (name, binding) in service["models"].object where !binding.isNull {
        var fields = binding.object
        for key in ["model_var", "endpoint_var"] where fields[key] == "" { fields[key] = nil }
        values["models"]?[name] = .object(fields)
      }
      if let limits = values["ulimits"] { values["ulimits"] = displayUlimits(limits, yaml: yaml) }
      if let limits = values["build"]?.object["ulimits"] {
        values["build"]?["ulimits"] = displayUlimits(limits, yaml: yaml)
      }
      if !yaml { values = withoutExtensions(values) }
      if let volumes = values["volumes"] {
        values["volumes"] = .array(
          volumes.array.map { item in
            guard item["bind"]["create_host_path"] == true else { return item }
            var mount = item
            mount["bind"] = .object(item["bind"].object.filter { $0.key != "create_host_path" })
            return mount
          })
      }
    }
    return values
  }

  private func displayUlimits(_ limits: Value, yaml: Bool) -> Value {
    .object(
      limits.object.mapValues { limit in
        if case .int(let single) = limit, single != 0 { return limit }
        let soft = limit["soft"].int ?? 0
        let hard = limit["hard"].int ?? 0
        if yaml { return ["soft": .int(soft), "hard": .int(hard)] }
        var fields: Object = [:]
        if soft != 0 { fields["soft"] = .int(soft) }
        if hard != 0 { fields["hard"] = .int(hard) }
        return .object(fields)
      })
  }

  func displayModel(_ model: Value, yaml: Bool) -> Value {
    var fields = model.object
    if options.command == "config", !options.has("no-interpolate"), fields["jobs"] == [:] {
      fields["jobs"] = nil
    }
    for kind in ["services", "jobs"] {
      for (name, service) in model[kind].object {
        var entry = serviceFields(service, yaml: yaml)
        if options.command == "config", kind == "jobs", !options.rendersUninterpolatedModel,
          case .array(let schedules) = entry["triggers"]?["schedule"]
        {
          entry["triggers"]?["schedule"] = .array(
            schedules.map { schedule in
              var fields = schedule.object
              for key in ["cron", "timezone"] where fields[key] == "" { fields[key] = nil }
              return .object(fields)
            })
        }
        if !yaml, options.rendersUninterpolatedModel, !options.has("no-normalize") {
          if entry["environment"] == .array([]) { entry["environment"] = .null }
          if entry["build"]?["args"] == .array([]) { entry["build"]?["args"] = .null }
        }
        if yaml, kind == "jobs", options.command == "config", !options.has("no-interpolate"),
          !options.has("lock-image-digests")
        {
          entry["name"] = .string(name)
        }
        fields[kind]?[name] = .object(entry)
      }
    }
    for kind in ["networks", "volumes", "secrets", "configs", "models"] {
      for (key, resource) in model[kind].object {
        guard case .object(var config) = resource else { continue }
        if !options.has("no-interpolate") {
          if config["name"] == "" { config["name"] = nil }
          if kind == "secrets" { config["x-#value"] = nil }
          if kind == "configs" || kind == "secrets" {
            for field in ["file", "environment", "content", "template_driver"]
            where config[field] == "" {
              config[field] = nil
            }
          }
          if kind == "networks", case .object(var ipam) = config["ipam"] {
            if ipam["driver"] == "" { ipam["driver"] = nil }
            if ipam["options"] == [:] { ipam["options"] = nil }
            if case .array(let pools) = ipam["config"] {
              ipam["config"] = pools.isEmpty ? nil : .array(pools.map(displayPool))
            }
            config["ipam"] = yaml && ipam.isEmpty ? nil : .object(ipam)
          }
        }
        if kind == "models" && !options.has("no-interpolate") {
          if config["model"] == "" { config["model"] = nil }
          if config["context_size"] == 0 { config["context_size"] = nil }
          if config["runtime_flags"] == .array([]) { config["runtime_flags"] = nil }
        }
        if !yaml && !options.has("no-interpolate") { config = withoutExtensions(config) }
        fields[kind]?[key] = .object(config)
      }
    }
    let result = Value.object(fields)
    if options.has("no-interpolate") || options.command != "config" { return result }
    return result.escapingInterpolation(inKeys: true)
  }

  private func displayPool(_ pool: Value) -> Value {
    var fields = pool.object
    for key in ["subnet", "gateway", "ip_range"] where fields[key] == "" { fields[key] = nil }
    if fields["aux_addresses"] == [:] { fields["aux_addresses"] = nil }
    return .object(fields)
  }

  private func withoutExtensions(_ fields: Object) -> Object {
    var result = fields.filter { !$0.key.hasPrefix("x-") }
    for (key, value) in result {
      switch key {
      case "args", "annotations", "driver_opts", "environment", "labels", "options", "sysctls",
        "additional_contexts", "storage_opt", "aux_addresses":
        continue
      case "networks", "depends_on", "models", "ulimits":
        result[key] = .object(value.object.mapValues(withoutNestedExtensions))
      default:
        result[key] = withoutNestedExtensions(value)
      }
    }
    return result
  }

  private func withoutNestedExtensions(_ value: Value) -> Value {
    switch value {
    case .object(let fields): return .object(withoutExtensions(fields))
    case .array(let entries): return .array(entries.map(withoutNestedExtensions))
    default: return value
    }
  }

  private func pinImages(in input: Value, override: Bool) async throws -> Value {
    var resolved: [String: Value] = [:]
    func pin(_ raw: String) async throws -> Value {
      if let cached = resolved[raw] { return cached }
      let target = try ImageTarget(raw, platform: nil)
      let reference: String
      if let separator = raw.firstIndex(of: "@") {
        reference = target.qualifiedName(keepingTag: false) + raw[separator...]
      } else {
        let source = try OCIReference(raw)
        let registry = try OCIRegistry(
          source, insecure: options.values("insecure-registry").contains(source.domain))
        let descriptor = try await registry.resolve()
        reference = target.qualifiedName(keepingTag: true) + "@" + descriptor.digest
      }
      let pinned = try ImageTarget(reference, platform: nil)
      resolved[raw] = .string(pinned.reference)
      return .string(pinned.reference)
    }

    let typedJSON = !options.has("no-interpolate") && options.value("format") == "json"
    func resolveContainer(_ item: Value, lock: Bool) async throws -> Value {
      var result: Value = lock ? (typedJSON ? ["command": .null, "entrypoint": .null] : [:]) : item
      if let image = item["image"].string, !image.isEmpty { result["image"] = try await pin(image) }
      var mounts: [Value] = []
      for mount in item["volumes"].array {
        guard mount["type"] == "image", let source = mount["source"].string else {
          if !lock { mounts.append(mount) }
          continue
        }
        var pinned = mount
        pinned["source"] = try await pin(source)
        mounts.append(pinned)
      }
      if !mounts.isEmpty { result["volumes"] = .array(mounts) }
      return result
    }

    var output: Value = override ? ["services": [:]] : input
    if override && typedJSON { output["name"] = "" }
    for kind in ["services", "jobs"] {
      for (name, item) in input[kind].object.sorted(by: { $0.key < $1.key }) {
        var container = try await resolveContainer(item, lock: override)
        let steps = item["pre_start"].array
        if override, steps.contains(where: { !$0["image"].isNull }) {
          let message =
            "service \(name): --lock-image-digests omits pre_start hooks to avoid appending them twice. Use --resolve-image-digests to pin their images"
          cli.progressWarning(message, resource: .service(name), text: message)
        } else if !override && !steps.isEmpty {
          var pinned: [Value] = []
          for step in steps { pinned.append(try await resolveContainer(step, lock: false)) }
          container["pre_start"] = .array(pinned)
        }
        output[kind][name] = container
      }
    }
    return output
  }
}
