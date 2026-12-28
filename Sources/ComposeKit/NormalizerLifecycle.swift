import Darwin
import Foundation

extension Normalization {
  func deploy(_ value: Value) throws -> Value? {
    if modelOnly {
      var deploy = value
      let devices = deploy["resources"]["reservations"]["devices"]
      if !devices.isNull {
        let field = at("resources").at("reservations").at("devices")
        deploy["resources"]["reservations"]["devices"] = try field.deviceRequests(devices)
      }
      return deploy
    }
    if value.isNull { return nil }
    var deploy = try mapping(value)
    for key in ["mode", "endpoint_mode"] where deploy[key] == "" { deploy[key] = nil }
    try apply("replicas", &deploy) { .int(try $0.integer($1)) }
    try apply("labels", &deploy) { .object(try $0.keyValues($1)) }
    if deploy["labels"] == .object([:]) { deploy["labels"] = nil }
    if deploy["resources"] == nil { deploy["resources"] = .object([:]) }
    try apply("resources", &deploy) { field, value in
      var resources = try field.mapping(value)
      for kind in ["limits", "reservations"] {
        try field.apply(kind, &resources) { field, value in
          var limit = try field.mapping(value)
          try field.apply("cpus", &limit) { try $0.nonzeroFloat32($1) }
          try field.apply("memory", &limit) {
            let n = try $0.bytes($1)
            return n == 0 ? nil : .string(String(n))
          }
          try field.apply("pids", &limit) {
            let n = try $0.integer($1)
            return n == 0 ? nil : .int(n)
          }
          try field.apply("devices", &limit) { try $0.deviceRequests($1) }
          try field.apply("generic_resources", &limit) { try $0.genericResources($1) }
          for key in ["devices", "generic_resources"] where limit[key] == .array([]) {
            limit[key] = nil
          }
          return .object(limit)
        }
      }
      return .object(resources)
    }
    if deploy["placement"] == nil { deploy["placement"] = .object([:]) }
    try apply("placement", &deploy) { field, value in
      var placement = try field.mapping(value)
      for key in ["constraints", "preferences"] where placement[key] == .array([]) {
        placement[key] = nil
      }
      try field.apply("max_replicas_per_node", &placement) {
        let n = try $0.integer($1, range: 0...Int.max)
        return n == 0 ? nil : .int(n)
      }
      return .object(placement)
    }
    try apply("restart_policy", &deploy) { field, value in
      var policy = try field.mapping(value)
      for key in ["delay", "window"] {
        try field.apply(key, &policy) { try $0.duration($1) }
      }
      try field.apply("max_attempts", &policy) { .int(try $0.integer($1, range: 0...Int.max)) }
      return .object(policy)
    }
    for key in ["update_config", "rollback_config"] {
      try apply(key, &deploy) { field, value in
        var config = try field.mapping(value)
        for key in ["delay", "monitor"] {
          try field.apply(key, &config) {
            let n = try $0.duration($1)
            return n == "0s" ? nil : n
          }
        }
        try field.apply("parallelism", &config) { .int(try $0.integer($1, range: 0...Int.max)) }
        try field.apply("max_failure_ratio", &config) { try $0.nonzeroFloat32($1) }
        return .object(config)
      }
    }
    return .object(deploy)
  }

  private func genericResources(_ value: Value) throws -> Value {
    try mapList(value) { field, value in
      var resource = try field.mapping(value)
      try field.apply("discrete_resource_spec", &resource) { field, value in
        var spec = try field.mapping(value)
        spec["kind"] = spec["kind"] ?? ""
        var count = spec["value"] ?? 0
        if case .double(let number) = count { count = .double(number.rounded(.towardZero)) }
        spec["value"] = .int(try field.at("value").integer(count))
        return .object(spec)
      }
      return .object(resource)
    }
  }

  func effectiveRestart(_ value: Value?, policy: Value) throws -> Value? {
    let restart = try at("restart").string(value ?? "")
    let condition = try at("deploy").at("restart_policy").at("condition").string(
      policy["condition"].string.map(Value.string) ?? "")
    let attempts: UInt64?
    switch policy["max_attempts"] {
    case .null: attempts = nil
    case .int(let number): attempts = UInt64(exactly: number)
    case .double(let number): attempts = UInt64(exactly: number)
    case .string(let text) where !text.hasPrefix("+"): attempts = UInt64(text)
    default: return value
    }
    guard policy["max_attempts"].isNull || attempts != nil else { return value }
    let aliases = [
      "always": "always", "any": "always", "no": "no", "none": "no",
      "on-failure": "on-failure", "unless-stopped": "unless-stopped",
    ]
    let parts = restart.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let existing = parts.first.flatMap { aliases[String($0)] }
    let replacement = aliases[condition]
    if !restart.isEmpty && existing == nil || !condition.isEmpty && replacement == nil {
      return value
    }
    guard let finalPolicy = replacement ?? existing else { return value }
    let retryCount = parts.count == 2 && !parts[1].hasPrefix("+") ? UInt64(parts[1]) : nil
    guard parts.count != 2 || retryCount != nil else { return value }
    var conflict = existing != nil && existing != finalPolicy
    var retries = conflict ? nil : retryCount
    if let attempts {
      if finalPolicy == "on-failure" {
        if let retries, retries != attempts { conflict = true }
        retries = attempts
      } else if attempts != 0 {
        guard existing != nil else { return value }
        conflict = true
      }
    }
    let output = retries.map { finalPolicy + ":\($0)" } ?? finalPolicy
    if conflict {
      let message =
        "\(path): deploy.restart_policy takes precedence over restart. Effective restart policy is \(output)"
      AppleCLI(options: options).progressWarning(message, resource: .compose, text: message)
    }
    return .string(output)
  }

  func hook(_ value: Value) throws -> Value {
    var fields = try mapping(value)
    fields["command"] = try at("command").command(fields["command"] ?? .null)
    try apply("environment", &fields) { field, value in
      let entries = try field.keyValues(value, allowUnassigned: true)
      return entries.isEmpty ? nil : .object(entries)
    }
    try apply("privileged", &fields) { try $0.boolean($1) ? true : nil }
    return .object(fields)
  }

  static func inheritedContainerFields(_ service: Object) -> Value {
    let excluded: Set<String> = [
      "attach", "build", "container_name", "depends_on", "deploy", "develop", "expose", "extends",
      "external_links", "healthcheck", "links", "ports", "post_start", "pre_start", "pre_stop",
      "profiles", "provider", "restart", "scale", "stdin_open", "tty", "volumes",
    ]
    return .object(service.filter { !excluded.contains($0.key) && !$0.key.hasPrefix("x-") })
  }

  func canonicalInheritedEntry(_ key: String, _ item: Value) throws -> Value {
    switch key {
    case "devices": return try at(key).canonicalDevice(item)
    case "configs", "secrets":
      return try .object(at(key).canonicalFileMount(item, secret: key == "secrets"))
    default: return item
    }
  }

  func preStart(_ value: Value, from service: Object) throws -> Value {
    var base = Self.inheritedContainerFields(service).object
    if addsDefaults {
      try ServiceEnvironment.canonicalizeFiles(in: &base, directory: directory, options: options)
    }
    let inherited = Value.object(base)
    return try mapList(value) { field, entry in
      var hook = try field.mapping(entry)
      try ServiceEnvironment.canonicalizeFiles(in: &hook, directory: directory, options: options)
      if field.addsDefaults {
        var merged = try ComposeMerge.inherit(
          inherited, in: .object(hook), canonicalEntry: field.canonicalInheritedEntry)
        if field.modelOnly {
          merged = ProjectDocuments.restoreSequences(merged, base: inherited, overlay: entry)
        }
        hook = try field.mapping(merged)
      }
      try field.validateDeviceRequests(.object(hook))
      try field.normalizeContainer(&hook, role: .initStep)
      if !field.modelOnly {
        try field.apply("per_replica", &hook) { try $0.boolean($1) ? true : nil }
      }
      return .object(hook)
    }
  }

  func develop(_ value: Value) throws -> Value? {
    if value.isNull { return modelOnly ? .null : nil }
    var fields = try mapping(value)
    try apply("watch", &fields) {
      try $0.mapList($1) { field, value in
        var trigger = try field.mapping(value)
        let path = try field.at("path").string(trigger["path"] ?? .null, nonempty: true)
        if !field.options.has("no-path-resolution") {
          trigger["path"] = .string(try field.watchPath(path))
        }
        for key in ["include", "ignore"] {
          try field.apply(key, &trigger) {
            let entries = try $0.strings($1, scalarAllowed: true)
            return !modelOnly && entries.array.isEmpty ? nil : entries
          }
        }
        if !field.modelOnly {
          try field.apply("initial_sync", &trigger) { try $0.boolean($1) ? true : nil }
          trigger["exec"] = try field.at("exec").hook(trigger["exec"] ?? .object([:]))
        }
        return .object(trigger)
      }
    }
    if !modelOnly && fields["watch"] == .array([]) { fields["watch"] = nil }
    return .object(fields)
  }

  func watchPath(_ value: String) throws -> String {
    let path = hostPath(value)
    guard !path.contains("\0") else { throw ComposeError("invalid watch path") }
    // Compose resolves the first symbolic link even when the watched child does not exist yet.
    for component in path.split(separator: "/") {
      let prefix = String(path[..<component.endIndex])
      var info = stat()
      guard lstat(prefix, &info) == 0 else { break }
      guard info.st_mode & S_IFMT == S_IFLNK else { continue }
      guard let target = realpath(prefix, nil) else {
        throw ComposeError(
          "cannot resolve watch path \(prefix): \(String(cString: strerror(errno)))")
      }
      defer { free(target) }
      return String(cString: target) + path[component.endIndex...]
    }
    return path
  }
}
