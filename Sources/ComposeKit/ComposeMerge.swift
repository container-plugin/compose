enum ComposeMerge {
  static func merge(_ base: Value, _ overlay: Value, path: [String] = []) throws -> Value {
    try merged(base, overlay, at: path) ?? .null
  }

  static func inherit(
    _ base: Value, in hook: Value, canonicalEntry: (String, Value) throws -> Value
  ) throws -> Value {
    var fields = base.object
    for (key, value) in hook.object {
      guard let previous = fields[key], !previous.isNull else {
        fields[key] = value
        continue
      }
      let path = ["services", "hook", key]
      switch rule(at: path) {
      case .unique(.envFile), .unique(.option), .unique(.device), .unique(.secret),
        .unique(.config):
        guard !value.isNull else { continue }
        func entries(_ list: Value) throws -> [Value] {
          try asSequence(list, at: path).map { try canonicalEntry(key, $0) }
        }
        fields[key] = try mergeSequence(
          entries(previous), entries(value), rule: .append, at: path)
      default:
        fields[key] = try merged(previous, value, at: path)
      }
    }
    return .object(fields)
  }

  private static func merged(_ base: Value?, _ overlay: Value, at path: [String]) throws -> Value? {
    switch overlay {
    case .reset:
      return nil
    case .overrideValue(let value):
      return try merged(nil, value, at: path)
    default:
      break
    }

    let rule = rule(at: path)
    if rule == .ipam, let base {
      guard case .array(let pools) = base, case .array(let changes) = overlay else {
        throw invalid("IPAM config must be a sequence", at: path)
      }
      return try mergePools(pools, changes, at: path)
    }
    if rule == .keyValue {
      if overlay.isNull { return base ?? .null }
      if base == nil, path.count == 3, path[2] == "labels",
        ["configs", "secrets", "volumes"].contains(path[0]), case .array(let entries) = overlay
      {
        return try mergeSequence([], entries, rule: .standard, at: path)
      }
      var result = try keyValues(base, at: path)
      for (key, value) in try keyValues(overlay, at: path) {
        result[key] = try merged(nil, value, at: path + [key])
      }
      return .object(result)
    }

    let base = rule == .replace ? nil : base
    if overlay.isNull, rule != .logging, rule != .ulimit { return base ?? .null }
    if let base, !base.isNull {
      switch rule {
      case .build:
        return try mergeMappings(
          asBuild(base, at: path), asBuild(overlay, at: path), at: path)
      case .unique(.buildContext), .hosts:
        let entries = rule == .hosts ? asHosts : contextEntries
        var previous = try entries(base, path)
        var additions = overlay
        if case .object(let fields) = overlay {
          previous.removeAll { entry in
            guard let key = entry.string?.prefix(while: { $0 != "=" }) else { return false }
            switch fields[String(key)] {
            case .reset, .overrideValue: return true
            default: return false
            }
          }
          additions = try mergeMappings([:], fields, at: path)
        }
        return try mergeSequence(
          previous, entries(additions, path), rule: rule == .hosts ? .append : rule, at: path)
      case .namedMapping(let dependency):
        return try mergeMappings(
          asNamedMapping(base, dependency: dependency, at: path),
          asNamedMapping(overlay, dependency: dependency, at: path), at: path)
      case .append, .unique(.envFile), .unique(.option):
        return try mergeSequence(
          asSequence(base, at: path), asSequence(overlay, at: path), rule: rule, at: path)
      case .logging:
        guard case .object = base, case .object = overlay else {
          throw invalid("cannot merge logging: expected a mapping", at: path)
        }
        if let oldDriver = base.object["driver"],
          let newDriver = overlay.object["driver"], oldDriver != newDriver
        {
          return try merged(nil, overlay, at: path)
        }
      case .ulimit:
        if case .object = base, case .object = overlay {
          break
        }
        return try merged(nil, overlay, at: path)
      default:
        break
      }
    }

    switch (base, overlay) {
    case (.object(let base), .object(let overlay)):
      return try mergeMappings(base, overlay, at: path)
    case (.array(let base), .array(let overlay)):
      return try mergeSequence(base, overlay, rule: rule, at: path)
    case (.object, _), (.array, _):
      throw invalid("cannot replace a mapping or sequence with a different YAML type", at: path)
    case (_, .object(let overlay)):
      return try mergeMappings([:], overlay, at: path)
    case (_, .array(let overlay)):
      let seedRule = rule == .append || rule == .appendBuildSequence ? .standard : rule
      return try mergeSequence([], overlay, rule: seedRule, at: path)
    default:
      return overlay
    }
  }

  private enum Rule: Equatable {
    case replace, keyValue, build, append, appendBuildSequence, hosts, logging
    case ulimit, standard, volumes, ports, ipam
    case namedMapping(dependency: Bool)
    case unique(Unique)
  }

  private enum Unique: Equatable {
    case device, secret, config, envFile, expose, option, buildContext
  }

  private static func rule(at path: [String]) -> Rule {
    guard let root = path.first, path.count >= 3 else { return .standard }
    let field = Array(path.dropFirst(2))
    if root == "jobs", field == ["triggers", "schedule"] { return .append }
    if root == "services" || root == "jobs" {
      switch field {
      case ["command"], ["entrypoint"], ["healthcheck", "test"]: return .replace
      case ["environment"], ["labels"], ["annotations"], ["sysctls"],
        ["build", "args"], ["build", "labels"],
        ["deploy", "labels"]:
        return .keyValue
      case ["build"]: return .build
      case ["build", "additional_contexts"]: return .unique(.buildContext)
      case ["depends_on"]: return .namedMapping(dependency: true)
      case ["networks"], ["models"]: return .namedMapping(dependency: false)
      case ["label_file"], ["deploy", "resources", "reservations", "devices"],
        ["deploy", "resources", "reservations", "generic_resources"]:
        return .append
      case ["build", "cache_from"], ["build", "cache_to"], ["build", "platforms"],
        ["build", "secrets"]:
        return .appendBuildSequence
      case ["dns"], ["dns_opt"], ["dns_search"], ["tmpfs"], ["links"], ["profiles"],
        ["cap_add"], ["cap_drop"], ["build", "tags"]:
        return .unique(.option)
      case ["extra_hosts"], ["build", "extra_hosts"]: return .hosts
      case ["logging"]: return .logging
      case ["ports"]: return .ports
      case ["volumes"]: return .volumes
      case ["devices"]: return .unique(.device)
      case ["secrets"]: return .unique(.secret)
      case ["configs"]: return .unique(.config)
      case ["env_file"]: return .unique(.envFile)
      case ["expose"]: return .unique(.expose)
      default:
        if field.count == 3 && field.first == "networks"
          && (field.last == "aliases" || field.last == "link_local_ips")
        {
          return .unique(.option)
        }
        if field.count == 2 && field.first == "ulimits" { return .ulimit }
      }
    }
    if ["networks", "volumes", "secrets", "configs"].contains(root), field == ["labels"] {
      return .keyValue
    }
    if root == "networks", field == ["ipam", "config"] { return .ipam }
    return .standard
  }

  private static func mergeMappings(_ base: Object, _ overlay: Object, at path: [String]) throws
    -> Value
  {
    var result = base
    var fields = overlay
    if path.count == 5, path.first == "services", path[2...3] == ["develop", "watch"],
      let legacy = fields.removeValue(forKey: "x-initialSync"), fields["initial_sync"] == nil
    {
      fields["initial_sync"] = legacy
    }
    for (key, value) in fields {
      result[key] = try merged(result[key], value, at: path + [key])
    }
    return .object(result)
  }

  private static func mergeSequence(
    _ base: [Value], _ overlay: [Value], rule: Rule, at path: [String]
  ) throws
    -> Value
  {
    let incoming = try overlay.enumerated().compactMap { index, item in
      try merged(nil, item, at: path + [String(index)])
    }
    if rule == .ports { return .array(uniquePorts(base + incoming)) }
    if rule == .volumes {
      let merged = uniqueVolumes(base, adding: incoming)
      return .array(uniqueVolumes(merged, adding: []))
    }
    if case .unique(let kind) = rule {
      return .array(uniqueEntries(base + incoming) { identity(of: $0, kind: kind) })
    }
    if rule == .replace || rule == .ipam || base.isEmpty && rule == .standard {
      return .array(incoming)
    }
    if rule == .append || rule == .appendBuildSequence {
      var seen = Set(base)
      return .array(base + incoming.filter { seen.insert($0).inserted })
    }
    var seen: Set<Value> = []
    return .array((base + incoming).filter { seen.insert($0).inserted })
  }

  private static func mergePools(_ base: [Value], _ overlay: [Value], at path: [String]) throws
    -> Value
  {
    var pools = base
    for (offset, pool) in overlay.enumerated() {
      let itemPath = path + [String(offset)]
      let fields: Object
      let replacesPool: Bool
      switch pool {
      case .reset: continue
      case .object(let mapping):
        fields = mapping
        replacesPool = false
      case .overrideValue(.object(let mapping)):
        fields = mapping
        replacesPool = true
      default:
        throw invalid("IPAM pool must be a mapping", at: itemPath)
      }
      let identity = try fields["subnet"].flatMap {
        try merged(nil, $0, at: itemPath + ["subnet"])
      }
      if case .string(let subnet) = identity, !subnet.isEmpty,
        let index = pools.firstIndex(where: { $0["subnet"] == .string(subnet) })
      {
        let previous = replacesPool ? [:] : pools[index].object
        pools[index] = try mergeMappings(previous, fields, at: itemPath)
      } else {
        pools.append(try mergeMappings([:], fields, at: itemPath))
      }
    }
    return .array(pools)
  }

  private static func uniqueVolumes(_ base: [Value], adding overlay: [Value]) -> [Value] {
    var result: [Value] = []
    var positions: [Value: Int] = [:]
    for (index, item) in (base + overlay).enumerated() {
      let key: Value
      if case .string(let spec) = item {
        guard let parts = volumeShorthandParts(spec) else {
          result.append(item)
          continue
        }
        let target = parts.count > 1 ? parts[1] : spec
        // Earlier documents have already canonicalized their short mount targets.
        key = .string(index < base.count ? cleanContainerPath(target) : target)
      } else {
        key = item.object["target"] ?? item
      }
      if let position = positions[key] {
        result[position] = item
      } else {
        positions[key] = result.count
        result.append(item)
      }
    }
    return result
  }

  private static func keyValues(_ value: Value?, at path: [String]) throws -> Object {
    switch value {
    case nil, .null: return [:]
    case .object(let fields): return fields
    case .array(let entries):
      var result: Object = [:]
      for (index, entry) in entries.enumerated() {
        let itemPath = path + [String(index)]
        guard let item = try merged(nil, entry, at: itemPath) else { continue }
        guard case .string(let text) = item else {
          throw invalid("expected a KEY or KEY=VALUE string", at: itemPath)
        }
        if let separator = text.firstIndex(of: "=") {
          result[String(text[..<separator])] = .string(
            String(text[text.index(after: separator)...]))
        } else {
          result[text] = .null
        }
      }
      return result
    default:
      throw invalid("expected a mapping or a sequence of KEY=VALUE strings", at: path)
    }
  }

  private static func asBuild(_ value: Value, at path: [String]) throws -> Object {
    switch value {
    case .string: return ["context": value]
    case .object(let fields): return fields
    default: throw invalid("expected a build context or mapping", at: path)
    }
  }

  private static func asNamedMapping(_ value: Value, dependency: Bool, at path: [String]) throws
    -> Object
  {
    if case .object(let fields) = value { return fields }
    let defaultValue: Value =
      dependency ? ["condition": "service_started", "required": true] : .null
    var result: Object = [:]
    for item in try asSequence(value, at: path) {
      guard case .string(let name) = item else {
        throw invalid("expected a sequence of names", at: path)
      }
      result[name] = defaultValue
    }
    return result
  }

  private static func asSequence(_ value: Value, at path: [String]) throws -> [Value] {
    switch value {
    case .string: return [value]
    case .array(let items): return items
    default: throw invalid("expected a string or sequence", at: path)
    }
  }

  private static func contextEntries(_ value: Value, at path: [String]) throws -> [Value] {
    guard case .object(let fields) = value else { return try asSequence(value, at: path) }
    return fields.sorted { $0.key < $1.key }.map { key, value in
      .string(value.scalarText.map { key + "=" + $0 } ?? key)
    }
  }

  private static func asHosts(_ value: Value, at path: [String]) throws -> [Value] {
    guard case .object(let fields) = value else { return try asSequence(value, at: path) }
    return try fields.sorted { $0.key < $1.key }.flatMap { name, addresses in
      try asSequence(addresses, at: path + [name]).map { address in
        guard case .string(let ip) = address else {
          throw invalid("expected a host address", at: path + [name])
        }
        return .string("\(name)=\(ip)")
      }
    }
  }

  private static func identity(of item: Value, kind: Unique) -> Value {
    switch kind {
    case .device:
      if case .object = item { return item.object["target"] ?? item }
      if case .string(let spec) = item {
        let parts = spec.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        return .string(parts.count > 1 ? String(parts[1]) : spec)
      }
    case .secret, .config:
      let prefix = kind == .secret ? "/run/secrets/" : "/"
      if let target = item["target"].string {
        return .string(target.hasPrefix("/") ? target : prefix + target)
      }
      if let source = item["source"].string ?? item.string { return .string(prefix + source) }
    case .envFile:
      return item.object["path"] ?? item
    case .expose:
      if let scalar = item.string { return .string(scalar) }
    case .option, .buildContext:
      if let spec = item.string { return .string(String(spec.prefix { $0 != "=" })) }
    }
    return item
  }

  static func uniquePorts(_ entries: [Value]) -> [Value] {
    uniqueEntries(entries, by: portIdentity)
  }

  static func uniqueAssignments(_ entries: [Value]) -> Value {
    .array(uniqueEntries(entries) { identity(of: $0, kind: .option) })
  }

  private static func uniqueEntries(_ entries: [Value], by identity: (Value) -> Value) -> [Value] {
    var result: [Value] = []
    var positions: [Value: Int] = [:]
    for entry in entries {
      let key = identity(entry)
      if let index = positions[key] {
        result[index] = entry
      } else {
        positions[key] = result.count
        result.append(entry)
      }
    }
    return result
  }

  private static func portIdentity(_ item: Value) -> Value {
    guard case .object(let fields) = item else { return item.string.map(Value.string) ?? item }
    guard let target = fields["target"] else { return item }
    let host = fields["host_ip"] ?? "0.0.0.0"
    let published = fields["published"] ?? .null
    let proto = fields["protocol"] ?? "tcp"
    if case .int(let number) = target, case .string(let port) = published,
      case .string(let address) = host, case .string(let transport) = proto
    {
      return .string("\(address):\(port):\(number)/\(transport)")
    }
    return .array([host, published, target, proto])
  }

  private static func invalid(_ problem: String, at path: [String]) -> ComposeError {
    let location = path.isEmpty ? "Compose document" : path.joined(separator: ".")
    return ComposeError("\(location): \(problem)")
  }
}
