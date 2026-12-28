import Foundation

extension Value {
  var resourceScalarText: String? {
    guard case .double(let number) = self, number.isFinite, abs(number) >= 1_000_000,
      let text = scalarText, !text.contains("e")
    else { return scalarText }
    let magnitude = text.drop(while: { $0 == "-" })
    let exponent = magnitude.prefix(while: { $0 != "." }).count - 1
    let digits = magnitude.filter { $0 != "." }
    let fractionalDigits = digits.reversed().drop(while: { $0 == "0" }).reversed().dropFirst()
    let fraction = fractionalDigits.isEmpty ? "" : ".\(String(fractionalDigits))"
    let power = exponent < 10 ? "0\(exponent)" : String(exponent)
    return "\(number < 0 ? "-" : "")\(digits.prefix(1))\(fraction)e+\(power)"
  }
}

extension Project {
  @discardableResult
  mutating func selectProfiles(
    options: Options, exactTargets: [String], activateJobProfiles: Bool = true
  ) throws -> Set<String> {
    var active = Set(options.values("profile"))
    if active.isEmpty {
      active = Set(
        (environment["COMPOSE_PROFILES"] ?? "").split(separator: ",").map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines)
        })
    }
    let configuredProfiles = active
    let targets = Set(exactTargets)
    var configuredServices = Set<String>()
    var available = Set<String>()
    for kind in ["services", "jobs"] {
      for (key, workload) in model[kind].object {
        let names = workload["profiles"].strings
        for profile in names {
          guard profile.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil else {
            throw ComposeError("\(kind.dropLast()) \(key) has invalid profile '\(profile)'")
          }
        }
        let enabled =
          names.isEmpty || configuredProfiles.contains("*")
          || !configuredProfiles.isDisjoint(with: names)
        if kind == "services" {
          available.formUnion(names)
          if enabled { configuredServices.insert(key) }
        }
        if !enabled, targets.contains(key), kind == "services" || options.command == "run" {
          active.formUnion(names)
        }
      }
    }
    profiles = available.sorted()
    guard !active.contains("*") else { return configuredServices }
    for kind in ["services", "jobs"] where !model[kind].isNull {
      let enabledProfiles = kind == "jobs" && !activateJobProfiles ? configuredProfiles : active
      let included = model[kind].object.filter { key, item in
        let names = item["profiles"].strings
        let enabled = names.isEmpty || !enabledProfiles.isDisjoint(with: names)
        if kind == "services" && !enabled { disabledServices[key] = item }
        if kind == "jobs" && !enabled { disabledJobs.insert(key) }
        return enabled
      }
      model[kind] = .object(included)
    }
    return configuredServices
  }

  func resourceKeys(_ kind: String, for selected: [String], includingInit: Bool = true) -> Set<
    String
  > {
    var keys = Set<String>()
    let containers = selected.compactMap {
      services[$0] ?? disabledServices[$0] ?? model["jobs"].object[$0]
    }.flatMap {
      includingInit ? [$0] + $0["pre_start"].array : [$0]
    }
    for service in containers {
      switch kind {
      case "networks", "models": keys.formUnion(service[kind].object.keys)
      case "volumes":
        for mount in service[kind].array where mount["type"] == "volume" {
          if let key = mount["source"].string { keys.insert(key) }
        }
      case "configs", "secrets":
        for entry in service[kind].array + service["build"][kind].array {
          if let key = entry["source"].string ?? entry.string { keys.insert(key) }
        }
      default: break
      }
    }
    return keys
  }

  mutating func removeUnavailableOptionalDependencies() {
    let enabled = services
    for (name, service) in enabled {
      let dependencies = service["depends_on"].object
      let remaining = dependencies.filter {
        enabled[$0.key] != nil || $0.value["required"] != false
      }
      guard remaining.count != dependencies.count else { continue }
      var fields = service.object
      fields["depends_on"] = remaining.isEmpty ? nil : .object(remaining)
      model["services"][name] = .object(fields)
    }
  }

  mutating func resolveResources(options: Options, validating selected: Set<String>? = nil) throws {
    var root = model.object
    let normalized = !options.has("no-normalize")
    let rendering = options.command == "config"
    let raw = rendering && options.rendersUninterpolatedModel
    let jobs = model["jobs"].object.keys.sorted()
    let scheduled = options.registersJobs ? scheduledWorkloadNames.sorted() : []
    let serviceNames = services.keys.sorted()
    let workloads = serviceNames + jobs
    let checkedServices = selected?.sorted() ?? serviceNames
    for kind in ["networks", "volumes", "secrets", "configs", "models"] {
      var used = resourceKeys(kind, for: workloads)
      let checkInit = !rendering || kind == "volumes"
      let validating = checkedServices + (kind == "volumes" ? jobs : scheduled)
      var checked =
        checkInit && validating == workloads
        ? used : resourceKeys(kind, for: validating, includingInit: checkInit)
      if kind == "secrets" && options.command == "build" && !disabledServices.isEmpty {
        let includeDependencies = options.has("print") || options.has("with-dependencies")
        let buildServices = try order(
          options.arguments, dependencies: includeDependencies ? .all : .none)
        for dependency in buildContextDependencies(for: buildServices) {
          guard let build = disabledServices[dependency]?["build"] else { continue }
          for secret in build["secrets"].array {
            if let name = secret["source"].string ?? secret.string {
              used.insert(name)
              checked.insert(name)
            }
          }
        }
      }
      let entries = root[kind]?.object ?? [:]
      if !raw && !options.has("no-consistency") {
        for key in checked.sorted() where entries[key] == nil {
          let workload = validating.first {
            resourceKeys(kind, for: [$0], includingInit: checkInit).contains(key)
          }
          let owner = workload.map { services[$0] != nil ? "service \($0)" : "job \($0)" }
          throw ComposeError("\(owner ?? "project") refers to undefined \(kind.dropLast()) \(key)")
        }
      }
      var resources: Object = [:]
      for (key, entry) in entries {
        let external =
          entry["external"].bool == true
          || ["t", "y"].contains(entry["external"].string?.lowercased() ?? "")
        if kind == "networks" {
          let physicalName = external ? entry["name"].string ?? key : networkName(key)
          if !external, entry["name"].string == nil, physicalName != "\(name)_\(key)" {
            shortenedNetworkNames[key] = physicalName
          }
          if ["up", "create"].contains(options.command) {
            declaredNetworkNames.insert(physicalName)
          }
        }
        if kind == "volumes", !external, entry["name"].string == nil {
          let physicalName = volumeName(key)
          if physicalName != "\(name)_\(key)" { shortenedVolumeNames[key] = physicalName }
        }
        guard
          raw || options.has("all-resources") || used.contains(key)
            || (options.command != "config" && !model["jobs"].object.isEmpty)
        else { continue }
        if raw && !normalized && entry.isNull {
          resources[key] = entry
          continue
        }
        var fields = entry.object
        if raw, kind == "configs", entry["environment"] == "COMPOSE_PROJECT_NAME" {
          fields["content"] = .string(name)
        }
        if kind != "models" && (!raw || normalized) {
          if external {
            let invalid = fields.keys.filter {
              !["name", "external"].contains($0) && !$0.hasPrefix("x-")
                && !(kind == "networks" && $0 == "ipam" && entry[$0] == .object([:]))
            }
            if options.command != "config" && kind != "volumes" && !invalid.isEmpty
              && (selected == nil || checked.contains(key) || options.has("all-resources"))
            {
              throw ComposeError(
                "\(kind).\(key) is external and cannot set \(invalid.sorted().joined(separator: ", "))"
              )
            }
            if !raw { fields["external"] = true }
            if normalized && fields["name"] == nil { fields["name"] = .string(key) }
          } else {
            if !raw { fields["external"] = nil }
            if normalized && fields["name"] == nil { fields["name"] = .string("\(name)_\(key)") }
          }
          if kind == "networks" && !options.has("no-interpolate") && fields["ipam"] == nil {
            fields["ipam"] = [:]
          }
          for field in ["labels", "driver_opts"] where !raw && fields[field] != nil {
            let entries = try resourceMapping(entry[field], path: "\(kind).\(key).\(field)")
            fields[field] = entries.object.isEmpty ? nil : entries
          }
          if !raw && fields["driver"] == "" { fields["driver"] = nil }
          if kind == "networks" && !raw {
            for field in ["internal", "attachable"] where fields[field] == false {
              fields[field] = nil
            }
          }
        }
        resources[key] = .object(fields)
      }
      let hasRawSection = raw && kind != "models" && root[kind] != nil
      root[kind] = hasRawSection || !resources.isEmpty ? .object(resources) : nil
    }
    model = .object(root)
  }

  private func resourceMapping(_ value: Value, path: String) throws -> Value {
    var entries = value.object.mapValues { Value.string($0.resourceScalarText ?? "") }
    for item in value.array {
      guard let text = item.string else { throw ComposeError("expected a string in \(path)") }
      let pieces = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      entries[String(pieces.first ?? "")] = .string(pieces.count == 2 ? String(pieces[1]) : "")
    }
    return .object(entries)
  }

  mutating func validateConsistency(including selected: Set<String>?) throws {
    var graph = self
    if let selected {
      graph.model["services"] = .object(
        services.filter { name, service in
          if selected.contains(name) { return true }
          graph.disabledServices[name] = service
          return false
        })
    }
    let checked = try graph.order([])
    let jobs = model["jobs"].object
    for (name, job) in jobs {
      try validateMountTargets(job, path: "jobs.\(name)")
      for (dependency, settings) in job["depends_on"].object
      where services[dependency] == nil && jobs[dependency] == nil {
        if settings["required"] == false,
          disabledServices[dependency] != nil || disabledJobs.contains(dependency)
        {
          continue
        }
        if disabledJobs.contains(dependency) {
          throw ComposeError("job \(name) depends on disabled job \(dependency)")
        }
        throw ComposeError("job \(name) depends on undefined service or job \(dependency)")
      }
    }
    for key in checked.sorted() {
      guard let service = services[key] else { continue }
      try graph.validateServiceOptions(service, name: key)
      if service["image"].isNull && service["build"].isNull && service["provider"].isNull {
        throw ComposeError("service \(key) has neither an image nor a build context")
      }
      if !service["network_mode"].isNull && !service["networks"].object.isEmpty {
        throw ComposeError("service \(key) cannot set both network_mode and networks")
      }
      let scale = service["scale"].int
      let replicas = service["deploy"]["replicas"].int
      if let scale, !service["deploy"].isNull {
        if let replicas, scale != replicas {
          throw ComposeError("service \(key) has conflicting scale and deploy.replicas")
        }
        model["services"][key]["deploy"]["replicas"] = .int(scale)
      }
      for (field, count) in [("scale", scale), ("deploy.replicas", replicas)]
      where (count ?? 0) < 0 {
        throw ComposeError("services.\(key).\(field) must be greater than or equal to zero")
      }
      if !service["container_name"].isNull && (scale ?? replicas ?? 1) > 1 {
        throw ComposeError("service \(key) cannot scale with a fixed container_name")
      }
      if !service["build"]["dockerfile"].isNull && !service["build"]["dockerfile_inline"].isNull {
        throw ComposeError("service \(key) cannot declare both dockerfile and dockerfile_inline")
      }
      if let check = service["healthcheck"]["test"].strings.first,
        !["CMD", "CMD-SHELL", "NONE"].contains(check)
      {
        throw ComposeError(
          "services.\(key).healthcheck.test must start with CMD, CMD-SHELL, or NONE")
      }
      if let platform = service["platform"].string {
        let supported = service["build"]["platforms"].strings
        if !supported.isEmpty && !supported.contains(platform) {
          throw ComposeError("service \(key) build platforms do not include \(platform)")
        }
      }
      for (dependency, rule) in service["depends_on"].object {
        if services[dependency] == nil && disabledServices[dependency] == nil {
          throw ComposeError("service \(key) depends on undefined service \(dependency)")
        }
        if let condition = rule["condition"].string,
          !["service_started", "service_healthy", "service_completed_successfully"].contains(
            condition)
        {
          throw ComposeError(
            "unsupported dependency condition for \(key) on \(dependency): \(condition)")
        }
      }
    }
  }
}
