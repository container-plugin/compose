import Darwin
import Foundation

extension Normalization {
  func ports(_ value: Value) throws -> Value {
    try mapList(value) { field, item in
      guard case .object(let declaration) = item else { return item }
      return .object(try field.longPort(declaration))
    }
  }

  func canonicalizePorts(in service: Value) throws -> Value {
    guard let ports = service.object["ports"] else { return service }
    var result = service
    result["ports"] = try at("ports").canonicalPorts(ports)
    return result
  }

  private func canonicalPorts(_ value: Value) throws -> Value {
    let entries = try list(value)
    try requirePortTargets(entries)
    var canonical: [Value] = []
    for (index, item) in entries.enumerated() {
      let field = at("[\(index)]")
      switch item {
      case .object(var binding):
        if !options.has("no-interpolate"), case .string(let text) = binding["target"] {
          guard let target = Int(text) else { throw field.at("target").error("must be an integer") }
          binding["target"] = .int(target)
        }
        canonical.append(.object(binding))
      case .int, .string:
        do {
          canonical += try field.shortPorts(try field.scalar(item)).map(Value.object)
        } catch let error as ComposeError {
          guard modelOnly, case .string = item else { throw error }
          return .array(entries)
        }
      default:
        throw field.error("must be an integer, a string, or a mapping")
      }
    }
    try requirePortTargets(canonical)
    return .array(ComposeMerge.uniquePorts(canonical))
  }

  private func requirePortTargets(_ entries: [Value]) throws {
    for (index, item) in entries.enumerated() {
      if case .object(let binding) = item, binding["target"] == nil {
        throw at("[\(index)]").error("is missing a target port")
      }
    }
  }

  private func portRange(_ text: String) throws -> ClosedRange<Int> {
    guard let range = containerPortRange(text, minimum: 0) else {
      throw error("has an invalid port or range \(text.debugDescription)")
    }
    return range
  }

  private func longPort(_ declaration: Object) throws -> Object {
    var binding = declaration
    if binding["mode"] == nil { binding["mode"] = "ingress" }
    if binding["protocol"] == nil { binding["protocol"] = "tcp" }
    if let host = binding["host_ip"] {
      let field = at("host_ip")
      try field.validateIP(field.string(host))
    }
    guard !modelOnly else { return binding }
    let inspecting = ["config", "alpha viz"].contains(options.command)
    let range = inspecting ? 0...Int.max : 1...65535
    let target = try at("target").integer(binding["target"] ?? .null, range: range)
    let port = UInt32(truncatingIfNeeded: target)
    binding["target"] = port == 0 ? nil : .int(Int(port))
    for key in ["app_protocol", "mode", "name", "protocol"] {
      try apply(key, &binding) { field, value in
        let text = try field.string(value)
        return text.isEmpty ? nil : .string(text)
      }
    }
    try apply("published", &binding) { field, value in
      let text = try field.scalar(value)
      if text.isEmpty { return nil }
      if !inspecting { _ = try field.portRange(text) }
      return .string(text)
    }
    return binding
  }

  private func shortPorts(_ value: String) throws -> [Object] {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    guard let last = parts.last else { throw error("must specify a target port") }
    let targetParts = last.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    let requested = targetParts.count == 2 ? targetParts[1].lowercased() : ""
    let portProtocol = requested.isEmpty ? "tcp" : requested
    guard ["tcp", "udp", "sctp"].contains(portProtocol) else {
      throw error("has an invalid port protocol \(portProtocol.debugDescription)")
    }
    let targets = try at("target").portRange(String(targetParts.first ?? ""))
    let publishedPort = parts.dropLast().last.map(String.init) ?? ""
    let published =
      publishedPort.isEmpty ? nil : try at("published").portRange(publishedPort)
    if let published, targets.count > 1 && targets.count != published.count {
      throw error("must pair target and published ranges of equal size")
    }
    var host = parts.dropLast(2).joined(separator: ":")
    if host.hasPrefix("["), host.hasSuffix("]") {
      host = String(host.dropFirst().dropLast())
      guard !host.isEmpty else { throw error("has an empty bracketed host IP") }
    }
    if !host.isEmpty { try at("host_ip").validateIP(host) }
    let ordered =
      targets.count == 1 ? [targets.lowerBound] : targets.sorted { String($0) < String($1) }
    return ordered.map { target in
      var port: Object = ["mode": "ingress", "protocol": .string(portProtocol)]
      if target != 0 { port["target"] = .int(target) }
      if !host.isEmpty { port["host_ip"] = .string(host) }
      if let published {
        let first = published.lowerBound + target - targets.lowerBound
        port["published"] = .string(
          targets.count == 1 && published.count > 1
            ? "\(first)-\(published.upperBound)" : String(first)
        )
      }
      return port
    }
  }

  private func validateIP(_ host: String) throws {
    var ip4 = in_addr()
    var ip6 = in6_addr()
    guard inet_pton(AF_INET, host, &ip4) == 1 || inet_pton(AF_INET6, host, &ip6) == 1 else {
      throw error("has an invalid host IP \(host.debugDescription)")
    }
  }

  func volume(_ value: Value, role: ContainerRole) throws -> Value {
    var mount: Object
    if case .string(let shorthand) = value {
      do {
        mount = try shortVolume(shorthand)
      } catch is ComposeError where modelOnly && role == .initStep {
        // The uninterpolated init model retains short mounts it cannot parse.
        return value
      }
    } else {
      mount = try mapping(value)
    }
    let type = try at("type").string(mount["type"] ?? .null, nonempty: true)
    guard ["bind", "volume", "tmpfs", "cluster", "npipe", "image"].contains(type) else {
      throw at("type").error("has unknown mount type \(type.debugDescription)")
    }
    if role == .workload || options.command != "config" {
      let target = try at("target").string(
        mount["target"] ?? .null, nonempty: options.command != "config")
      mount["target"] = .string(addsDefaults ? cleanContainerPath(target) : target)
    }
    if !modelOnly && mount["target"] == "" { mount["target"] = nil }
    if type == "bind" && !options.has("no-path-resolution") {
      let source = try at("source").string(mount["source"] ?? .null, nonempty: true)
      mount["source"] = .string(hostPath(source, preserveWindows: true))
    } else {
      try apply("source", &mount) { field, value in
        let source = try field.string(value)
        return source.isEmpty && !field.modelOnly ? nil : .string(source)
      }
    }
    if !modelOnly {
      try apply("read_only", &mount) { try $0.boolean($1) ? true : nil }
    }
    try apply("consistency", &mount) { try $0.mountOption($1) }
    try apply("bind", &mount) { field, value in
      var options = try field.mapping(value)
      let createHostPath = options["create_host_path"] ?? true
      options["create_host_path"] =
        field.modelOnly
        ? createHostPath : .bool(try field.at("create_host_path").boolean(createHostPath))
      try field.apply("propagation", &options) { try $0.mountOption($1) }
      return .object(options)
    }
    try apply("volume", &mount) { field, value in
      var options = try field.mapping(value)
      try field.apply("nocopy", &options) {
        if $0.modelOnly { return $1 }
        return try $0.boolean($1) ? true : nil
      }
      if !field.modelOnly {
        try field.apply("labels", &options) {
          let labels = try $0.keyValues($1)
          return labels.isEmpty ? nil : .object(labels)
        }
      }
      try field.apply("subpath", &options) { try $0.mountOption($1) }
      return .object(options)
    }
    try apply("tmpfs", &mount) { field, value in
      var options = try field.mapping(value)
      try field.apply("size", &options) { field, value in
        if field.modelOnly { return value }
        let size = try field.bytes(value)
        guard size >= 0 else { throw field.error("must be nonnegative") }
        return size == 0 ? nil : .string(String(size))
      }
      try field.apply("mode", &options) { field, value in
        do {
          if case .string(let text) = value, text.first == "+" || text.first == "-" {
            throw field.error("must be an octal mode that fits in 32 bits")
          }
          let mode = try field.mode(value, prefixed: false)
          return mode == 0 && !field.modelOnly ? nil : .int(mode)
        } catch is ComposeError where field.modelOnly {
          return value
        }
      }
      return .object(options)
    }
    try apply("image", &mount) { field, value in
      var options = try field.mapping(value)
      try field.apply("subpath", &options) { try $0.mountOption($1) }
      return .object(options)
    }
    return .object(mount)
  }

  private func mountOption(_ value: Value) throws -> Value? {
    let text = try string(value)
    return text.isEmpty && !modelOnly ? nil : value
  }

  func shortVolume(_ text: String) throws -> Object {
    guard let parts = volumeShorthandParts(text) else {
      throw error("must be TARGET or SOURCE:TARGET[:OPTIONS]")
    }
    let source = parts.count > 1 ? parts[0] : ""
    let target = cleanContainerPath(parts.count > 1 ? parts[1] : parts[0])
    let bind =
      [".", "/", "~", "\\\\"].contains { source.hasPrefix($0) }
      || (source.first?.isLetter == true && source.dropFirst().first == ":")
    var mount: Object = ["type": bind ? "bind" : "volume", "target": .string(target)]
    if !source.isEmpty { mount["source"] = .string(source) }
    var bindOptions: Object = bind ? ["create_host_path": true] : [:]
    var volumeOptions: Object = [:]
    if parts.count == 3 {
      for mode in parts[2].split(separator: ",", omittingEmptySubsequences: false) {
        switch mode {
        case "ro": mount["read_only"] = true
        case "rw": mount["read_only"] = nil
        case "nocopy": volumeOptions["nocopy"] = true
        case "z", "Z": bindOptions["selinux"] = .string(String(mode))
        case "private", "rprivate", "shared", "rshared", "slave", "rslave":
          bindOptions["propagation"] = .string(String(mode))
        default: break
        }
      }
    }
    if !bindOptions.isEmpty { mount["bind"] = .object(bindOptions) }
    if !bind || !volumeOptions.isEmpty { mount["volume"] = .object(volumeOptions) }
    return mount
  }

  func canonicalFileMount(_ value: Value, secret: Bool) throws -> Object {
    var mount: Object
    if case .string = value {
      mount = ["source": value]
    } else {
      mount = try mapping(value)
    }
    if secret && mount["target"] == nil {
      // Docker Compose renders its nil string formatting when the declaration omits source.
      mount["target"] = .string("/run/secrets/\(mount["source"]?.string ?? "%!s(<nil>)")")
    }
    return mount
  }

  func fileMount(_ value: Value, secret: Bool, allowsMissingSource: Bool = false) throws -> Value {
    var mount = try canonicalFileMount(value, secret: secret)
    let requiresSource = !modelOnly && !allowsMissingSource
    let source = try mount["source"].map { try at("source").string($0, nonempty: requiresSource) }
    if requiresSource && source == nil {
      throw at("source").error("must be a nonempty string without NUL")
    }
    if modelOnly { return .object(mount) }
    if source == "" { mount["source"] = nil }
    for key in ["target", "uid", "gid"] {
      try apply(key, &mount) { field, value in
        let text = try field.scalar(value)
        return text.isEmpty ? nil : .string(text)
      }
    }
    try apply("mode", &mount) { .string("0" + String(try $0.mode($1), radix: 8)) }
    return .object(mount)
  }
}

func volumeShorthandParts(_ text: String) -> [String]? {
  var parts: [String] = []
  var token = ""
  var interpolationDepth = 0
  for scalar in text.unicodeScalars {
    switch scalar {
    case "{" where token.hasSuffix("$"): interpolationDepth += 1
    case "}" where interpolationDepth > 0: interpolationDepth -= 1
    case ":" where interpolationDepth == 0:
      if token.unicodeScalars.count != 1 || token.first?.isLetter != true {
        parts.append(token)
        token = ""
        continue
      }
    default: break
    }
    token.unicodeScalars.append(scalar)
  }
  parts.append(token)
  guard interpolationDepth == 0, parts.count <= 3, !parts.contains("") else { return nil }
  return parts
}

func cleanContainerPath(_ path: String) -> String {
  let root = path.hasPrefix("/")
  var components: [Substring] = []
  for component in path.split(separator: "/") {
    if component == "." { continue }
    if component == ".." {
      if let last = components.last, last != ".." {
        components.removeLast()
        continue
      }
      if root { continue }
    }
    components.append(component)
  }
  let joined = components.joined(separator: "/")
  return root ? "/" + joined : joined.isEmpty ? "." : joined
}

func containerPortRange(_ text: String, minimum: Int) -> ClosedRange<Int>? {
  let parts = text.split(separator: "-", omittingEmptySubsequences: false)
  let permitted = minimum...65535
  guard (1...2).contains(parts.count),
    let first = parts.first, let start = Int(first), permitted.contains(start),
    let last = parts.last, let end = Int(last), permitted.contains(end), start <= end
  else { return nil }
  return start...end
}
