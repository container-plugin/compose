import Foundation

enum Normalizer {
  static func service(
    _ service: Value, name: String, directory: URL, options: Options,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> Value {
    let field = Normalization(
      path: "services.\(name)", directory: directory, options: options, environment: environment
    )
    return try field.normalizeService(field.canonicalizePorts(in: service))
  }
}

struct Normalization {
  var path: String
  let directory: URL
  let options: Options
  let environment: [String: String]

  var addsDefaults: Bool { !options.has("no-normalize") }
  var modelOnly: Bool { options.rendersUninterpolatedModel }
  var declarationEnvironment: [String: String] {
    guard modelOnly else { return environment }
    guard let name = environment["COMPOSE_PROJECT_NAME"] else { return [:] }
    return ["COMPOSE_PROJECT_NAME": name]
  }

  func at(_ key: String) -> Self {
    var field = self
    field.path += key.hasPrefix("[") ? key : ".\(key)"
    return field
  }

  func error(_ message: String) -> ComposeError {
    ComposeError("\(path) \(message)")
  }

  func mapping(_ value: Value) throws -> Object {
    guard case .object(let fields) = value else { throw error("must be a mapping") }
    return fields
  }

  func string(_ value: Value, nonempty: Bool = false) throws -> String {
    guard case .string(let text) = value, !text.contains("\0"), !nonempty || !text.isEmpty else {
      throw error(
        nonempty ? "must be a nonempty string without NUL" : "must be a string without NUL")
    }
    return text
  }

  func scalar(_ value: Value) throws -> String {
    guard let text = value.scalarText else { throw error("must be a scalar") }
    return try string(.string(text))
  }

  func integer(_ value: Value, range: ClosedRange<Int> = Int.min...Int.max) throws -> Int {
    let parsed: Int?
    if case .double(let number) = value {
      parsed = Int(exactly: number)
    } else {
      parsed = value.int
    }
    guard let number = parsed, range.contains(number) else {
      throw error("must be an integer in \(range.lowerBound)...\(range.upperBound)")
    }
    return number
  }

  func boolean(_ value: Value) throws -> Bool {
    switch try scalar(value).lowercased() {
    case "true", "yes", "y", "on", "1", "t": return true
    case "false", "no", "n", "off", "0", "f": return false
    default: throw error("must be a boolean")
    }
  }

  func list(_ value: Value) throws -> [Value] {
    guard case .array(let values) = value else { throw error("must be a list") }
    return values
  }

  func mapList(
    _ value: Value, _ transform: (Normalization, Value) throws -> Value
  ) throws -> Value {
    .array(try list(value).enumerated().map { try transform(at("[\($0.offset)]"), $0.element) })
  }

  func strings(_ value: Value, scalarAllowed: Bool = false) throws -> Value {
    if scalarAllowed, case .string = value {
      return .array([.string(try string(value))])
    }
    return try mapList(value) { .string(try $0.string($1)) }
  }

  func apply(
    _ key: String, _ fields: inout Object, _ transform: (Normalization, Value) throws -> Value?
  ) throws {
    guard let value = fields[key] else { return }
    do {
      fields[key] = try transform(at(key), value)
    } catch is ComposeError where modelOnly && containsInterpolation(value) {
      return
    }
  }

  private func containsInterpolation(_ value: Value) -> Bool {
    switch value {
    case .string(let text): return text.contains("$")
    case .array(let values): return values.contains(where: containsInterpolation)
    case .object(let fields): return fields.values.contains(where: containsInterpolation)
    default: return false
    }
  }

  func hostPath(_ value: String, preserveWindows: Bool = false) -> String {
    guard !options.has("no-path-resolution"), !value.isEmpty, !value.hasPrefix("/") else {
      return value
    }
    if preserveWindows && isWindowsAbsolutePath(value) { return value }
    return absolutePath(value, relativeTo: directory, home: environment["HOME"])
  }

  func keyValues(
    _ value: Value, allowUnassigned: Bool = false, allowEmptyKey: Bool = false
  ) throws -> Object {
    switch value {
    case .object(let input):
      return try input.reduce(into: Object()) { result, item in
        if item.value.isNull {
          result[item.key] = allowUnassigned ? .null : ""
        } else {
          let entry = at(item.key)
          guard let text = item.value.assignmentText else { throw entry.error("must be a scalar") }
          result[item.key] = .string(try entry.string(.string(text)))
        }
      }
    case .array(let input):
      return try input.enumerated().reduce(into: Object()) { result, item in
        let entry = at("[\(item.offset)]")
        let text = try entry.string(item.element)
        let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let key = parts.first, allowEmptyKey || !key.isEmpty else {
          throw entry.error("must name a key")
        }
        result[String(key)] =
          parts.count == 2 ? .string(String(parts[1])) : (allowUnassigned ? .null : "")
      }
    default:
      throw error("must be a mapping or a list of KEY=VALUE strings")
    }
  }

  func normalizeService(_ value: Value) throws -> Value {
    var fields = try mapping(value)
    if addsDefaults, fields["network_mode"] == nil, fields["provider"] == nil,
      fields["networks"] == nil || fields["networks"] == [] || fields["networks"] == [:]
    {
      fields["networks"] = ["default": .null]
    }
    if addsDefaults && fields["pull_policy"] == "if_not_present" {
      fields["pull_policy"] = "missing"
    }
    if let declarations = fields["environment"], addsDefaults || !declarations.array.isEmpty {
      fields["environment"] = ServiceEnvironment.declarations(
        declarations, from: declarationEnvironment)
    }
    let raw = fields
    try validateDeviceRequests(value)
    try normalizeContainer(&fields, role: .workload)
    try apply("build", &fields) { try $0.build($1) }
    if let ports = fields["ports"] { fields["ports"] = try at("ports").ports(ports) }
    if !modelOnly {
      try apply("expose", &fields) { try $0.mapList($1) { .string(try $0.scalar($1)) } }
    }
    try apply("healthcheck", &fields) { try $0.healthcheck($1) }
    try apply("triggers", &fields) { field, value in
      var triggers = try field.mapping(value)
      if !modelOnly {
        try field.apply("manual", &triggers) { .bool(try $0.boolean($1)) }
      }
      try field.apply("schedule", &triggers) { schedule, entries in
        if !modelOnly && entries == .array([]) { return nil }
        return .array(try schedule.list(entries))
      }
      return .object(triggers)
    }
    if !modelOnly {
      try apply("provider", &fields) { field, value in
        var provider = try field.mapping(value)
        try field.apply("options", &provider) { field, value in
          var options: Object = [:]
          for (key, item) in try field.mapping(value) {
            let items: [Value]
            if case .array(let array) = item { items = array } else { items = [item] }
            if !items.isEmpty {
              options[key] = .array(try items.map { .string(try field.at(key).scalar($0)) })
            }
          }
          return options.isEmpty ? nil : .object(options)
        }
        return .object(provider)
      }
    }
    try apply("develop", &fields) { try $0.develop($1) }
    try apply("deploy", &fields) { try $0.deploy($1) }
    if !modelOnly {
      try apply("scale", &fields) { .int(try $0.integer($1)) }
      try apply("attach", &fields) { .bool(try $0.boolean($1)) }
      for flag in ["stdin_open", "tty"] {
        try apply(flag, &fields) { try $0.boolean($1) ? true : nil }
      }
      for key in ["post_start", "pre_stop"] {
        try apply(key, &fields) { try $0.mapList($1) { try $0.hook($1) } }
      }
    }
    if let steps = fields["pre_start"] {
      fields["pre_start"] = try at("pre_start").preStart(steps, from: raw)
    }
    if addsDefaults, let policy = fields["deploy"]?["restart_policy"], !policy.isNull {
      fields["restart"] = try effectiveRestart(fields["restart"], policy: policy)
    }
    let dependencies = try dependencies(fields)
    if !dependencies.isEmpty || (modelOnly && fields["depends_on"] != nil) {
      fields["depends_on"] = .object(dependencies)
    } else {
      fields["depends_on"] = nil
    }
    guard !modelOnly else { return .object(fields) }
    for key in [
      "expose", "external_links", "links", "ports", "post_start", "pre_start", "pre_stop",
      "profiles",
    ]
    where fields[key] == .array([]) {
      fields[key] = nil
    }
    for key in ["container_name", "restart"] where fields[key] == "" { fields[key] = nil }
    return .object(fields)
  }

  enum ContainerRole {
    case workload, initStep
  }

  func normalizeContainer(_ fields: inout Object, role: ContainerRole) throws {
    try validateMemorySizes(.object(fields))
    for key in ["command", "entrypoint"] where !modelOnly {
      fields[key] = try at(key).command(fields[key] ?? .null)
    }
    for key in ["dns", "dns_search", "tmpfs"] where !modelOnly || key == "dns" {
      try apply(key, &fields) { field, value in
        let strings = try field.strings(value, scalarAllowed: true)
        return key == "dns" ? .array(strings.array.filter { $0 != "" }) : strings
      }
    }
    if !modelOnly {
      try apply("group_add", &fields) { try $0.mapList($1) { .string(try $0.scalar($1)) } }
      try apply("umask", &fields) { field, value in
        value.isNull ? nil : .int(try field.mode(value))
      }
    }
    try apply("extra_hosts", &fields) { try $0.extraHosts($1) }
    if role == .workload, options.command == "config", let devices = fields["devices"] {
      try at("devices").validateDeviceTargets(devices)
    }
    try apply("devices", &fields) { try $0.mapList($1) { try $0.device($1) } }
    try apply("gpus", &fields) { try $0.deviceRequests($1, shorthand: true) }
    try apply("ulimits", &fields) { try $0.ulimits($1) }
    if let mounts = fields["volumes"] {
      fields["volumes"] = try at("volumes").mapList(mounts) { try $0.volume($1, role: role) }
    }
    let rendersFileMounts =
      options.command == "config" || (options.command == "build" && options.has("print"))
    for key in ["configs", "secrets"] {
      try apply(key, &fields) {
        try $0.mapList($1) { field, mount in
          try field.fileMount(
            mount, secret: key == "secrets", allowsMissingSource: rendersFileMounts)
        }
      }
    }
    for key in ["annotations", "sysctls", "storage_opt"] where !modelOnly {
      try apply(key, &fields) { .object(try $0.keyValues($1)) }
    }
    try apply("models", &fields) { .object(try $0.namedEntries($1)) }
    try apply("networks", &fields) { .object(try $0.networks($1)) }
    try apply("mem_swappiness", &fields) { field, value in
      let percent = try field.integer(value, range: -1...100)
      if modelOnly { return value }
      return percent == 0 && options.command == "config" ? nil : .string(String(percent))
    }
    guard !modelOnly else { return }
    try normalizeResources(&fields)
    for key in ["init", "oom_kill_disable", "privileged", "read_only", "use_api_socket"] {
      try apply(key, &fields) { field, value in
        let enabled = try field.boolean(value)
        return enabled || key == "init" ? .bool(enabled) : nil
      }
    }
    for key in [
      "cap_add", "cap_drop", "configs", "devices", "device_cgroup_rules", "dns", "dns_opt",
      "dns_search",
      "extra_hosts", "gpus", "group_add", "secrets", "security_opt", "tmpfs", "volumes",
      "volumes_from",
      "annotations", "models", "networks", "storage_opt", "sysctls", "ulimits",
    ] where fields[key] == .array([]) || fields[key] == .object([:]) {
      fields[key] = nil
    }
    for key in [
      "cgroup", "cgroup_parent", "cpuset", "domainname", "hostname", "image", "ipc", "isolation",
      "mac_address", "network_mode", "pid", "platform", "pull_policy", "pull_refresh_after",
      "runtime",
      "stop_signal", "user", "userns_mode", "uts", "working_dir",
    ] where fields[key] == "" {
      fields[key] = nil
    }
  }

  func namedEntries(_ value: Value) throws -> Object {
    switch value {
    case .array:
      return try list(value).enumerated().reduce(into: Object()) { result, item in
        result[try at("[\(item.offset)]").string(item.element, nonempty: true)] = .null
      }
    case .object(let fields):
      for (key, value) in fields where !value.isNull { _ = try at(key).mapping(value) }
      return fields
    default:
      throw error("must be a mapping or a list of names")
    }
  }

  func networks(_ value: Value) throws -> Object {
    if modelOnly { return try namedEntries(value) }
    return try namedEntries(value).reduce(into: Object()) { result, item in
      let field = at(item.key)
      if item.value.isNull {
        result[item.key] = .null
        return
      }
      var network = try field.mapping(item.value)
      for key in ["aliases", "link_local_ips"] {
        try field.apply(key, &network) {
          let entries = try $0.strings($1)
          return entries.array.isEmpty ? nil : entries
        }
      }
      try field.apply("driver_opts", &network) {
        let entries = try $0.keyValues($1)
        return entries.isEmpty ? nil : .object(entries)
      }
      for key in ["interface_name", "ipv4_address", "ipv6_address", "mac_address"]
      where network[key] == "" {
        network[key] = nil
      }
      for key in ["priority", "gw_priority"] {
        try field.apply(key, &network) {
          let n = try $0.integer($1)
          return n == 0 ? nil : .int(n)
        }
      }
      try field.apply("use_service_name_alias", &network) { .bool(try $0.boolean($1)) }
      result[item.key] = .object(network)
    }
  }

  func dependencies(_ fields: Object) throws -> Object {
    let field = at("depends_on")
    var dependencies: Object = [:]
    if let value = fields["depends_on"] {
      let defaultRule: Value = ["condition": "service_started", "required": true]
      switch value {
      case .array:
        for (index, entry) in try field.list(value).enumerated() {
          dependencies[try field.at("[\(index)]").string(entry, nonempty: true)] = defaultRule
        }
      case .object(let rules):
        for (name, value) in rules {
          let rule = field.at(name)
          var config = try rule.mapping(value)
          let condition = try rule.at("condition").string(config["condition"] ?? "service_started")
          guard
            ["service_started", "service_healthy", "service_completed_successfully"].contains(
              condition)
          else {
            throw rule.at("condition").error("has unknown condition \(condition.debugDescription)")
          }
          config["condition"] = .string(condition)
          config["required"] = .bool(try rule.at("required").boolean(config["required"] ?? true))
          if !modelOnly {
            try rule.apply("restart", &config) { try $0.boolean($1) ? true : nil }
          }
          dependencies[name] = .object(config)
        }
      default:
        throw field.error("must be a mapping or a list of service names")
      }
    }
    guard addsDefaults else { return dependencies }
    func add(_ name: String, at field: Normalization, restart: Bool) throws {
      guard !name.isEmpty else { throw field.error("must name a referenced service") }
      if dependencies[name] == nil {
        var rule: Object = ["condition": "service_started", "required": true]
        if restart || modelOnly { rule["restart"] = .bool(restart) }
        dependencies[name] = .object(rule)
      }
    }
    if let links = fields["links"] {
      let field = at("links")
      for (index, item) in try field.list(links).enumerated() {
        let entry = field.at("[\(index)]")
        let spec = try entry.string(item, nonempty: true)
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
        let name = parts.count == 2 ? String(parts[0]) : spec
        try add(name, at: entry, restart: true)
      }
    }
    for key in ["network_mode", "ipc", "pid", "uts", "cgroup"] {
      guard let value = fields[key] else { continue }
      let field = at(key)
      let reference = try field.string(value)
      if reference.hasPrefix("service:") {
        try add(String(reference.dropFirst("service:".count)), at: field, restart: true)
      }
    }
    if let volumesFrom = fields["volumes_from"] {
      let field = at("volumes_from")
      for (index, item) in try field.list(volumesFrom).enumerated() {
        let entry = field.at("[\(index)]")
        let spec = try entry.string(item, nonempty: true)
        if spec.hasPrefix("container:") { continue }
        let name = String(spec.prefix { $0 != ":" })
        try add(name, at: entry, restart: false)
      }
    }
    return dependencies
  }
}
