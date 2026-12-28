extension Project {
  static func validateResources(_ model: Value) throws {
    for (name, volume) in model["volumes"].object {
      guard let flag = volume["external"].string?.lowercased(),
        ["true", "yes", "y", "on"].contains(flag)
      else { continue }
      if let key = volume.object.keys.sorted().first(where: {
        !["name", "external"].contains($0) && !$0.hasPrefix("x-")
      }) {
        throw ComposeError(
          "volumes.\(name): conflicting parameters \"external\" and \"\(key)\" specified")
      }
    }
    for kind in ["configs", "secrets"] {
      let sources =
        kind == "configs" ? ["file", "environment", "content"] : ["file", "environment"]
      for (name, entry) in model[kind].object {
        let fields = entry.object
        let count = sources.filter { fields[$0] != nil }.count
        let requiresSource = fields["driver"] == nil && fields["external"] == nil
        if count > 1 || (requiresSource && count == 0) {
          throw ComposeError(
            "\(kind).\(name) must specify exactly one of \(sources.joined(separator: ", "))")
        }
      }
    }
  }

  func validateDeclarations() throws {
    let jobs = model["jobs"].object
    if let name = jobs.keys.sorted().first(where: { services[$0] != nil }) {
      throw ComposeError("\(name) is declared both as a service and a job")
    }
    for (name, secret) in model["secrets"].object {
      if secret["external"].bool != true && (secret["file"].string ?? "").isEmpty
        && (secret["environment"].string ?? "").isEmpty
      {
        throw ComposeError("secrets.\(name) must declare a file or environment variable")
      }
    }
  }

  func validateContainerNames() throws {
    var names = Set<String>()
    for service in services.values {
      if let fixed = service["container_name"].string, !names.insert(fixed).inserted {
        throw ComposeError("container name '\(fixed)' is used more than once")
      }
    }
  }

  func validateMountTargets(
    _ container: Value, path: String, missingVolumeTarget: String? = nil
  ) throws {
    var mounts = Set<String>()
    let tmpfs = container["tmpfs"].strings.map { String($0.prefix { $0 != ":" }) }
    let volumes = container["volumes"].array.compactMap {
      $0["target"].string ?? missingVolumeTarget
    }
    for target in tmpfs + volumes {
      guard mounts.insert(target).inserted else {
        throw ComposeError("\(path) mounts target \(target) more than once")
      }
    }
  }

  func validateServiceOptions(_ service: Value, name: String) throws {
    for (key, context) in service["build"]["additional_contexts"].object {
      guard let value = context.string, value.hasPrefix("service:") else { continue }
      let target = String(value.dropFirst("service:".count))
      guard let other = services[target] ?? disabledServices[target], !other["build"].isNull else {
        throw ComposeError(
          "services.\(name).build.additional_contexts.\(key) needs a buildable service \(target)")
      }
    }
    if let mode = service["network_mode"].string, mode.hasPrefix("service:") {
      let target = String(mode.dropFirst("service:".count))
      guard services[target] != nil else {
        let state = disabledServices[target] == nil ? "undefined" : "disabled"
        throw ComposeError("service \(name) declares \(state) service \(target) for network_mode")
      }
    }
    for kind in ["configs", "secrets"]
    where service[kind].array.contains(where: { $0["source"].string == nil }) {
      throw ComposeError("service \(name) refers to undefined \(kind.dropLast()) with empty source")
    }
    try validateMountTargets(service, path: "services.\(name)")
    for (index, step) in service["pre_start"].array.enumerated() {
      try validateMountTargets(
        step, path: "services.\(name).pre_start[\(index)]", missingVolumeTarget: "")
    }
    for rule in service["develop"]["watch"].array {
      if let action = rule["action"].string, !["rebuild", "restart"].contains(action),
        rule["target"].string?.isEmpty != false
      {
        throw ComposeError("services.\(name).develop.watch requires a target for \(action)")
      }
    }
    let resources = service["deploy"]["resources"]
    for (key, section, field) in [
      ("cpus", "limits", "cpus"), ("pids_limit", "limits", "pids"),
      ("mem_limit", "limits", "memory"), ("mem_reservation", "reservations", "memory"),
    ] where !service[key].isNull && !resources[section].isNull {
      guard service[key] == resources[section][field] else {
        throw ComposeError(
          "services.\(name) has conflicting \(key) and deploy.resources.\(section).\(field)")
      }
    }
  }
}
