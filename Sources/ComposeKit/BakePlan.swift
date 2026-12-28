import Foundation

struct BakePlan {
  let definition: Value
  let servicesByTarget: [String: String]

  static func escapingStrings(_ value: Value) -> Value {
    switch value {
    case .string(let text):
      .string(escape(text))
    case .object(let entries):
      .object(
        Dictionary(
          uniqueKeysWithValues: entries.map { (escape($0.key), escapingStrings($0.value)) })
      )
    case .array(let values):
      .array(values.map(Self.escapingStrings))
    default:
      value
    }
  }

  private static func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "${", with: "$${").replacingOccurrences(of: "%{", with: "%%{")
  }
}

extension Engine {
  func bakePlan(for selected: [String], execution: Bool = false) throws -> BakePlan? {
    let ssh = try options.buildSSH(resolvePaths: execution)
    if !execution, let memory = options.value("memory") {
      let format =
        #/(?<amount>[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?) ?(?:[kmgtp](?:i?b)?|b)?/#
      guard let match = memory.lowercased().wholeMatch(of: format),
        let amount = Double(match.amount), amount.isFinite, amount >= 0
      else { throw ComposeError("invalid build memory limit '\(memory)'") }
    }
    guard !selected.isEmpty else { return nil }
    var buildNames = Set(selected)
    var definitionNames = execution ? buildNames : Set(try project.order(options.arguments))
    var enabled = project
    repeat {
      let previousBuilds = buildNames
      if !execution || options.command == "build" {
        buildNames.formUnion(project.buildContextDependencies(for: buildNames.sorted()))
      }
      let knownNames = definitionNames.union(buildNames).union(
        project.buildContextDependencies(for: definitionNames.sorted()))
      enabled.model["services"] = .object(
        project.services.merging(project.disabledServices.filter { knownNames.contains($0.key) }) {
          active, _ in active
        })
      if options.has("with-dependencies") {
        buildNames.formUnion(try enabled.order(buildNames.sorted()))
      }
      let expanded =
        execution
        ? knownNames.union(buildNames) : knownNames.union(try enabled.order(knownNames.sorted()))
      guard expanded != definitionNames || buildNames != previousBuilds else { break }
      definitionNames = expanded
    } while true

    let available = enabled.services
    let platforms = try execution ? [:] : bakePlatforms(for: definitionNames, services: available)
    let proxyArgs = execution && !cli.dryRun ? DockerBuildProxy.arguments() : [:]
    var ids: [String: String] = [:]
    var used: Set<String> = execution ? ["default"] : []
    for name in definitionNames.sorted() {
      var id = name.replacingOccurrences(of: ".", with: "_")
      while !used.insert(id).inserted { id += "_" }
      ids[name] = id
    }

    var targets: Object = [:]
    var group = Set<String>()
    var visiting = Set<String>()
    func add(_ name: String) throws {
      guard let id = ids[name], let config = available[name], !config["build"].isNull else {
        return
      }
      guard targets[id] == nil else { return }
      if buildNames.contains(name) { group.insert(id) }
      guard visiting.insert(name).inserted else {
        throw ComposeError("circular build context involving \(name)")
      }
      defer { visiting.remove(name) }
      var contexts = config["build"]["additional_contexts"].object
      for (key, context) in contexts {
        guard let reference = context.string, reference.hasPrefix("service:") else { continue }
        let source = String(reference.dropFirst("service:".count))
        guard let target = ids[source], let sourceConfig = available[source],
          !sourceConfig["build"].isNull
        else {
          throw ComposeError(
            "service \(name) requires build context from unavailable service \(source)")
        }
        try add(source)
        contexts[key] = .string("target:" + target)
      }
      targets[id] = try bakeTarget(
        for: name, config: config, contexts: contexts, platforms: platforms[name], ssh: ssh,
        proxyArgs: proxyArgs, execution: execution)
    }
    for name in definitionNames.sorted() {
      try add(name)
    }
    guard !group.isEmpty else { return nil }
    let definition: Value = [
      "group": ["default": ["targets": .array(group.sorted().map(Value.string))]],
      "target": .object(targets),
    ]
    return BakePlan(
      definition: execution ? definition : BakePlan.escapingStrings(definition),
      servicesByTarget: Dictionary(uniqueKeysWithValues: ids.map { ($0.value, $0.key) }))
  }

  private func bakePlatforms(for names: Set<String>, services: Object) throws -> [String: [String]]
  {
    let dockerDefaultNames =
      project.environment["DOCKER_DEFAULT_PLATFORM"]?.isEmpty == false
      ? project.dockerBuildDefaultServices ?? [] : []
    var platforms: [String: [String]] = [:]
    for name in names.union(dockerDefaultNames).sorted() {
      guard let service = services[name], !service["build"].isNull else { continue }
      let buildPlatforms = service["build"]["platforms"].strings
      let servicePlatform = service["platform"].string
      let setting =
        dockerDefaultNames.contains(name) ? "DOCKER_DEFAULT_PLATFORM" : "CONTAINER_DEFAULT_PLATFORM"
      guard let requested = servicePlatform ?? project.environment[setting], !requested.isEmpty
      else {
        continue
      }
      if buildPlatforms.isEmpty {
        platforms[name] = [requested]
      } else if !buildPlatforms.contains(requested) {
        if servicePlatform == nil {
          throw ComposeError(
            "service \(name) build.platforms does not include \(setting)=\(requested)")
        }
        throw ComposeError("service \(name) build.platforms does not include \(requested)")
      }
    }
    return platforms
  }

  private func bakeTarget(
    for name: String, config: Value, contexts: Object, platforms: [String]?, ssh: String?,
    proxyArgs: [String: String], execution: Bool
  ) throws -> Value {
    let build = config["build"]
    let inputs = try ImageBuild.inputs(for: name, build: build, project: project, options: options)
    let context = build["context"].string ?? project.directory.path
    var target: Object = [
      "labels": .object(inputs.labels.mapValues(Value.string)),
      "tags": .array(build["tags"].array + [.string(project.imageName(name, config: config))]),
    ]
    if !context.isEmpty { target["context"] = .string(context) }
    if !contexts.isEmpty { target["contexts"] = .object(contexts) }
    let args = proxyArgs.merging(inputs.args) { _, explicit in explicit }
    if !args.isEmpty { target["args"] = .object(args.mapValues(Value.string)) }
    if let inline = build["dockerfile_inline"].string {
      target["dockerfile-inline"] = .string(inline)
    } else if let path = build["dockerfile"].string {
      target["dockerfile"] = .string(bakeDockerfile(path, context: context, execution: execution))
    }
    for key in [
      "cache_from", "cache_to", "no_cache_filter", "network", "platforms", "shm_size", "target",
    ] {
      target[key.replacingOccurrences(of: "_", with: "-")] = build.object[key]
    }
    if let platforms { target["platforms"] = .array(platforms.map(Value.string)) }
    if build["pull"].bool == true || (options.command == "build" && options.has("pull")) {
      target["pull"] = true
    }
    if build["no_cache"].bool == true || options.has("no-cache") { target["no-cache"] = true }
    var entitlements = build["entitlements"].strings
    if build["privileged"] == true && !entitlements.contains("security.insecure") {
      entitlements.append("security.insecure")
    }
    if build["network"] == "host" && !entitlements.contains("network.host") {
      entitlements.append("network.host")
    }
    let attestations = ["provenance", "sbom"].compactMap { kind -> String? in
      let spec = "type=" + kind
      if execution, let flag = options.value(kind), !flag.isEmpty {
        if let enabled = parseComposeBoolean(flag) {
          return enabled ? spec : spec + ",disabled=true"
        }
        return spec + "," + flag
      }
      switch build[kind].string {
      case nil, "": return nil
      case "true": return spec
      case "false": return spec + ",disabled=true"
      case let value?: return spec + "," + value
      }
    }
    let limits = build["ulimits"].object.sorted { $0.key < $1.key }.map { name, limit in
      let value: String
      if let single = limit.int {
        value = single == 0 ? "0:0" : String(single)
      } else {
        value = "\(limit["soft"].string ?? "0"):\(limit["hard"].string ?? "0")"
      }
      return "\(name)=\(value)"
    }
    var hosts: [String: [String]] = [:]
    for mapping in build["extra_hosts"].strings {
      let parts = mapping.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      if parts.count == 2 { hosts[String(parts[0]), default: []].append(String(parts[1])) }
    }
    if !hosts.isEmpty {
      target["extra-hosts"] = .object(hosts.mapValues { .string($0.joined(separator: ",")) })
    }
    let secrets = try (execution ? [] : build["secrets"].array).compactMap { reference -> String? in
      let key = reference["source"].string ?? ""
      let target = reference["target"].string ?? ""
      let id = target.isEmpty ? key : target
      let definition = project.model["secrets"][key]
      if definition["external"].bool == true { return nil }
      let fields: [String]
      if let env = definition["environment"].string {
        fields = ["id=\(id)", "type=env", "env=\(env)"]
      } else if let file = definition["file"].string {
        fields = ["id=\(id)", "type=file", "src=\(file)"]
      } else {
        throw ComposeError("build secret '\(key)' requires a file or environment source")
      }
      return fields.map { field in
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else {
          return field
        }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
      }.joined(separator: ",")
    }
    var sshKeys = build["ssh"].strings.map { entry in
      guard let equal = entry.firstIndex(of: "="), entry.index(after: equal) == entry.endIndex
      else {
        return entry
      }
      return String(entry[..<equal])
    }
    if let ssh {
      if execution {
        let id = ssh.prefix { $0 != "=" }
        sshKeys.removeAll { $0.prefix { $0 != "=" } == id }
      }
      sshKeys.append(ssh)
    }
    for (key, values) in [
      ("secret", secrets), ("ssh", sshKeys), ("attest", attestations),
      ("entitlements", entitlements), ("ulimits", limits),
    ] where !values.isEmpty {
      target[key] = .array(values.map(Value.string))
    }
    let push = options.has("push") && config["image"].string?.isEmpty == false
    if options.has("check") {
      target["call"] = "lint"
    } else if build["platforms"].array.count > 1 {
      target["output"] = [.string("type=image,push=\(push)")]
    } else {
      target["output"] = [push ? "type=registry" : "type=docker"]
    }
    return .object(target)
  }

  private func bakeDockerfile(_ path: String, context: String, execution: Bool) -> String {
    guard context.hasPrefix("/"), !path.contains("://"), path != "-" else { return path }
    let directory = URL(fileURLWithPath: context, isDirectory: true)
    let absolute = absolutePath(path, relativeTo: directory)
    guard !execution else { return absolute }
    let recipe = URL(fileURLWithPath: absolute)
    let parent = recipe.deletingLastPathComponent()
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { return absolute }
    return parent.resolvingSymlinksInPath().appendingPathComponent(recipe.lastPathComponent).path
  }
}
