import Foundation

extension Normalization {
  func build(_ value: Value) throws -> Value {
    var build: Object
    if case .string = value {
      build = ["context": value]
    } else {
      build = try mapping(value)
    }
    if build["context"] == nil { build["context"] = "." }
    try apply("context", &build) { field, value in
      let context = try field.string(value)
      if context.isEmpty && !modelOnly && options.command == "config" { return nil }
      return .string(field.buildContext(context))
    }
    if addsDefaults && build["dockerfile"] == nil && build["dockerfile_inline"] == nil {
      build["dockerfile"] = "Dockerfile"
    }
    for key in ["dockerfile_inline", "dockerfile", "network", "isolation", "target"]
    where !modelOnly {
      try apply(key, &build) { field, value in
        let text = try field.string(value)
        return text.isEmpty ? nil : .string(text)
      }
    }
    try apply("args", &build) { field, value in
      if field.modelOnly {
        return field.addsDefaults
          ? ServiceEnvironment.declarations(
            value, from: field.declarationEnvironment, buildArgs: true)
          : value
      }
      var args = try field.keyValues(value, allowUnassigned: true, allowEmptyKey: true)
      if field.addsDefaults {
        for (key, value) in args where value.isNull {
          args[key] = field.environment[key].map(Value.string)
        }
      }
      if case .array = value,
        let invalid = args.keys.sorted().first(where: { $0.last?.isWhitespace == true })
      {
        throw field.error("environment variable \(invalid) is declared with a trailing space")
      }
      return args.isEmpty ? nil : .object(args)
    }
    if let contexts = build["additional_contexts"] {
      build["additional_contexts"] = try at("additional_contexts").additionalContexts(contexts)
    }
    try apply("ssh", &build) { try $0.ssh($1) }
    if !modelOnly { try apply("labels", &build) { .object(try $0.keyValues($1)) } }
    try apply("extra_hosts", &build) { try $0.extraHosts($1) }
    try apply("secrets", &build) { try $0.mapList($1) { try $0.fileMount($1, secret: false) } }
    try apply("ulimits", &build) { try $0.ulimits($1) }
    try apply("shm_size", &build) {
      if $0.modelOnly { return $1 }
      let n = try $0.bytes($1)
      return n == 0 ? nil : .string(String(n))
    }
    for key in ["provenance", "sbom"] {
      try apply(key, &build) { field, value in
        let text = try field.scalar(value)
        return text.isEmpty ? nil : .string(text)
      }
    }
    for key in ["no_cache", "privileged", "pull"] where !modelOnly {
      try apply(key, &build) { try $0.boolean($1) ? true : nil }
    }
    for key in ["entitlements", "cache_from", "cache_to", "no_cache_filter", "platforms", "tags"]
    where !modelOnly || key != "no_cache_filter" {
      try apply(key, &build) { try $0.strings($1, scalarAllowed: key == "no_cache_filter") }
    }
    for key in [
      "labels", "extra_hosts", "ssh", "secrets", "ulimits", "entitlements", "cache_from",
      "cache_to", "no_cache_filter", "platforms", "tags", "additional_contexts",
    ]
    where !modelOnly && (build[key] == .array([]) || build[key] == .object([:])) {
      build[key] = nil
    }
    return .object(build)
  }

  func canonicalBuild(_ value: Value) throws -> Value {
    guard case .object(var fields) = value else { return value }
    try apply("additional_contexts", &fields) { try $0.canonicalAdditionalContexts($1) }
    try apply("ssh", &fields) { try $0.canonicalSSH($1) }
    try apply("secrets", &fields) { field, value in
      try field.mapList(value) { .object(try $0.canonicalFileMount($1, secret: false)) }
    }
    return .object(fields)
  }

  private func canonicalAdditionalContexts(_ value: Value) throws -> Value {
    if case .object = value { return value }
    let entries = try strings(value)
    if let invalid = entries.strings.first(where: { !$0.contains("=") }) {
      guard modelOnly else { throw error("expected KEY=VALUE, got \(invalid.debugDescription)") }
      return entries
    }
    return .object(try keyValues(entries, allowEmptyKey: true))
  }

  func additionalContexts(_ value: Value) throws -> Value {
    let canonical = try canonicalAdditionalContexts(value)
    guard case .object(let contexts) = canonical else {
      return .array(canonical.strings.map { .string(buildContext($0)) })
    }
    if modelOnly && options.has("no-path-resolution") { return canonical }
    return .object(
      try contexts.mapValues { item in
        if item.isNull { return modelOnly ? .null : "" }
        return .string(buildContext(try scalar(item)))
      })
  }

  func buildContext(_ text: String) -> String {
    if text == "-" || text.contains("://")
      || ["service:", "github.com/", "git@"].contains(where: { text.hasPrefix($0) })
    {
      return text
    }
    return hostPath(text)
  }

  private func canonicalSSH(_ value: Value) throws -> Value {
    guard case .array(let entries) = value else { return value }
    for (index, item) in entries.enumerated() {
      let position = at("[\(index)]")
      let text = try position.string(item)
      guard text == "default" || text.contains("=") else {
        if modelOnly { return value }
        throw position.error("must specify SSH identity as ID=PATH or default")
      }
    }
    return .object(try keyValues(value, allowUnassigned: true, allowEmptyKey: true))
  }

  func ssh(_ value: Value) throws -> Value {
    func paths(_ value: String) -> String {
      resolveSSHPaths(value) { hostPath($0, preserveWindows: true) }
    }
    let canonical = try canonicalSSH(value)
    if case .array = canonical {
      return try mapList(canonical) { field, item in .string(paths(try field.string(item))) }
    }
    if modelOnly && options.has("no-path-resolution"), case .object = canonical { return canonical }
    let specs = try keyValues(canonical, allowUnassigned: true, allowEmptyKey: true)
    if modelOnly {
      return .object(
        specs.mapValues { item in
          guard let name = item.string, !name.isEmpty else { return item }
          return .string(paths(name))
        })
    }
    return .array(
      try specs.sorted { $0.key < $1.key }.map { key, value in
        let field = at(key)
        guard !key.contains("=") else {
          throw field.error("has an invalid SSH identity")
        }
        let path = value.isNull ? "" : try field.scalar(value)
        return .string(path.isEmpty && key == "default" ? key : key + "=" + paths(path))
      })
  }

  func extraHosts(_ value: Value) throws -> Value {
    if modelOnly { return value }
    var hosts: [String] = []
    func add(_ hostname: String, _ address: String) throws {
      guard !hostname.isEmpty, !hostname.contains(":"), !hostname.contains("=") else {
        throw error("has an invalid hostname \(hostname.debugDescription)")
      }
      let ip =
        address.count > 2 && address.hasPrefix("[") && address.hasSuffix("]")
        ? String(address.dropFirst().dropLast()) : address
      hosts.append(hostname + "=" + ip)
    }
    switch value {
    case .object(let mappings):
      for (hostname, value) in mappings {
        let field = at(hostname)
        if case .array = value {
          for address in try field.list(value) { try add(hostname, field.scalar(address)) }
        } else {
          try add(hostname, value.isNull ? "" : field.string(value))
        }
      }
    case .array(let entries):
      for (index, value) in entries.enumerated() {
        let field = at("[\(index)]")
        let mapping = try field.string(value)
        guard let split = mapping.firstIndex(of: "=") ?? mapping.firstIndex(of: ":") else {
          throw field.error("must specify HOST=IP")
        }
        let hostname = String(mapping[..<split])
        let addresses = mapping[mapping.index(after: split)...]
        for address in addresses.split(separator: ",", omittingEmptySubsequences: false) {
          try add(hostname, String(address))
        }
      }
    default: throw error("must be a mapping or a list of HOST=IP strings")
    }
    return .array(hosts.sorted().map(Value.string))
  }

  func validateDeviceTargets(_ value: Value) throws {
    for (index, entry) in try list(value).enumerated() {
      guard case .object(let device) = entry else { continue }
      _ = try at("[\(index)]").at("target").string(device["target"] ?? .null)
    }
  }

  func canonicalDevice(_ value: Value) throws -> Value {
    guard case .string = value else { return value }
    let parts = try string(value).split(
      separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count <= 3 else {
      if options.has("no-interpolate") {
        return ["source": "", "target": "", "permissions": "rwm"]
      }
      throw error("must be SOURCE[:TARGET[:PERMISSIONS]] or a device mapping")
    }
    let source = parts[0]
    let target = parts.count >= 2 && !parts[1].isEmpty ? parts[1] : source
    let permissions = parts.count == 3 ? parts[2] : "rwm"
    return [
      "source": .string(String(source)), "target": .string(String(target)),
      "permissions": .string(String(permissions)),
    ]
  }

  func device(_ value: Value) throws -> Value {
    var device = try mapping(canonicalDevice(value))
    _ = try at("source").string(device["source"] ?? .null, nonempty: options.command != "config")
    if !modelOnly {
      for key in ["source", "target", "permissions"] where device[key] == "" {
        device[key] = nil
      }
    }
    return .object(device)
  }

  func deviceRequests(_ value: Value, shorthand: Bool = false) throws -> Value {
    if shorthand, case .string(let count) = value {
      guard count == "all" else { throw error("must be all or a list of device requests") }
      return [["count": modelOnly ? "all" : -1]]
    }
    return try mapList(value) { field, value in
      var device = try field.mapping(value)
      if device["count"] == nil && device["device_ids"] == nil { device["count"] = "all" }
      if field.modelOnly { return .object(device) }
      try field.apply("count", &device) { field, value in
        let count =
          value.string?.lowercased() == "all" ? -1 : try field.integer(value, range: -1...Int.max)
        return count == 0 ? nil : .int(count)
      }
      try field.apply("options", &device) {
        let options = try $0.keyValues($1)
        return options.isEmpty ? nil : .object(options)
      }
      for key in ["capabilities", "device_ids"] where device[key] == .array([]) {
        device[key] = nil
      }
      if device["driver"] == "" { device["driver"] = nil }
      return .object(device)
    }
  }

  func validateDeviceRequests(_ container: Value) throws {
    let reservations = container["deploy"]["resources"]["reservations"]
    for (path, requests) in [
      ("gpus", container["gpus"]),
      ("deploy.resources.reservations.devices", reservations["devices"]),
    ] {
      for (index, request) in requests.array.enumerated() {
        let fields = request.object
        if fields["count"] != nil && fields["device_ids"] != nil {
          throw at(path).at("[\(index)]").error(
            #""count" and "device_ids" attributes are exclusive"#)
        }
      }
    }
  }

  func ulimits(_ value: Value) throws -> Value {
    let rendersLimits =
      options.command == "config" || (options.command == "build" && options.has("print"))
    func number(_ value: Value, at field: Normalization) throws -> Value {
      if !options.has("no-interpolate") {
        return .int(try field.integer(value))
      }
      guard case .int = value else { throw field.error("must be an integer") }
      return value
    }

    return try .object(
      mapping(value).reduce(into: Object()) { result, item in
        let field = at(item.key)
        if modelOnly {
          switch item.value {
          case .int, .string, .object:
            result[item.key] = item.value
            return
          default: throw field.error("must be an integer, string, or mapping")
          }
        }
        if case .object(var limits) = item.value {
          for key in ["soft", "hard"] {
            if limits[key] == nil && rendersLimits { continue }
            limits[key] = try number(limits[key] ?? .null, at: field.at(key))
          }
          result[item.key] = .object(limits)
        } else {
          result[item.key] = try number(item.value, at: field)
        }
      })
  }
}

extension Options {
  func buildSSH(resolvePaths: Bool = false) throws -> String? {
    guard command == "build", let value = self.value("ssh") else { return nil }
    if value.isEmpty || value == "default" { return "default" }
    guard let separator = value.firstIndex(of: "="), separator != value.startIndex else {
      throw ComposeError("invalid ssh key \(value.debugDescription)")
    }
    let path = String(value[value.index(after: separator)...])
    if path.isEmpty { return String(value[..<separator]) }
    guard resolvePaths else { return value }
    let directory = URL(
      fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return String(value[...separator])
      + resolveSSHPaths(path) {
        absolutePath($0, relativeTo: directory)
      }
  }
}

func resolveSSHPaths(_ paths: String, _ resolve: (String) -> String) -> String {
  paths.split(separator: ",", omittingEmptySubsequences: false)
    .map { $0.isEmpty ? "" : resolve(String($0)) }
    .joined(separator: ",")
}
