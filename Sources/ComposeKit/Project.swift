import Foundation

struct Project: Sendable {
  var name: String
  var directory: URL
  var files: [String]
  var model: Value
  var remoteFiles: [String: String] = [:]
  var environment: [String: String] = [:]
  var resourceValues: [String: [String: String]] = [:]
  var inputFiles = Set<URL>()
  var profiles: [String] = []
  var disabledServices: Object = [:]
  var dockerBuildDefaultServices: Set<String>?
  var disabledJobs = Set<String>()
  var declaredNetworkNames = Set<String>()
  var shortenedNetworkNames: [String: String] = [:]
  var shortenedVolumeNames: [String: String] = [:]
  var separator = "-"
  var modelRunnerEndpoint: ModelEndpoint?
  var relayImage: String?

  var configFiles: [String] { files.map { remoteFiles[$0] ?? $0 } }
  var services: Object { model["services"].object }

  func resourceValue(_ kind: String, _ key: String) -> String? {
    guard let variable = model[kind][key]["environment"].string else { return nil }
    return resourceValues[kind]?[key] ?? environment[variable]
  }

  enum ServiceSelectionError: LocalizedError {
    case missing(String)
    case job(String)

    var errorDescription: String? {
      switch self {
      case .missing(let name): "no such service: \(name)"
      case .job(let name): "job \(name) can only be triggered with container compose run"
      }
    }
  }

  func validateServiceNames(_ names: [String]) throws {
    let available = services
    let jobs = model["jobs"].object
    for name in names
    where available[name] == nil && disabledServices[name] == nil
      && !name.contains(where: "*?[".contains)
    {
      if jobs[name] != nil || disabledJobs.contains(name) { throw ServiceSelectionError.job(name) }
      throw ServiceSelectionError.missing(name)
    }
  }

  func selectServices(_ selectors: [String]) throws -> [String] {
    let available = services
    let names = available.keys.sorted()
    var seen = Set<String>()
    var selection: [String] = []
    for selector in selectors {
      let matches: [String]
      if available[selector] != nil {
        matches = [selector]
      } else {
        matches = ServicePattern(selector).map { pattern in names.filter(pattern.matches) } ?? []
      }
      if matches.isEmpty {
        if model["jobs"].object[selector] != nil || disabledJobs.contains(selector) {
          throw ServiceSelectionError.job(selector)
        }
        throw ServiceSelectionError.missing(selector)
      }
      selection += matches.filter { seen.insert($0).inserted }
    }
    return selection
  }

  enum DependencyScope {
    case none, required, all
  }

  func order(
    _ requested: [String], dependencies: DependencyScope = .all, checkConsistency: Bool = true,
    selectingServices: Bool = false
  ) throws -> [String] {
    let available = services
    let jobs = model["jobs"].object
    var result: [String] = []
    var visited = Set<String>()
    var visiting = Set<String>()
    var path: [String] = []
    func visit(_ name: String) throws {
      guard !visited.contains(name) else { return }
      guard let service = available[name] else {
        if jobs[name] != nil || disabledJobs.contains(name) {
          throw ComposeError("job \(name) can only be triggered with container compose run")
        }
        if disabledServices[name] != nil {
          throw ComposeError("service \(name) is disabled by its profiles")
        }
        throw ComposeError("no such service: \(name)")
      }
      guard visiting.insert(name).inserted else {
        if !checkConsistency { return }
        let cycle = path.drop { $0 != name } + [name]
        throw ComposeError("dependency cycle: \(cycle.joined(separator: " -> "))")
      }
      path.append(name)
      if dependencies != .none {
        let edges = service["depends_on"].object
        for dependency in edges.keys.sorted() {
          let optional = edges[dependency]?["required"].bool == false
          if dependencies == .required && optional { continue }
          if checkConsistency, jobs[name] == nil,
            jobs[dependency] != nil || disabledJobs.contains(dependency)
          {
            throw ComposeError("service \(name) cannot depend on job \(dependency)")
          }
          if available[dependency] == nil {
            if optional { continue }
            if selectingServices { throw ServiceSelectionError.missing(dependency) }
            let condition = disabledServices[dependency] != nil ? "disabled" : "undefined"
            throw ComposeError("service \(name) depends on \(condition) service \(dependency)")
          }
          try visit(dependency)
        }
      }
      path.removeLast()
      visiting.remove(name)
      visited.insert(name)
      result.append(name)
    }
    for name in requested.isEmpty ? available.keys.sorted() : requested { try visit(name) }
    return result
  }

  func buildContextDependencies(for selected: [String]) -> Set<String> {
    let available = services.merging(disabledServices) { active, _ in active }
    var visited = Set(selected)
    var pending = selected
    var dependencies = Set<String>()
    while let name = pending.popLast() {
      guard let service = available[name] else { continue }
      for context in service["build"]["additional_contexts"].object.values {
        guard let reference = context.string, reference.hasPrefix("service:") else { continue }
        let dependency = String(reference.dropFirst("service:".count))
        guard let config = available[dependency], !config["build"].isNull else { continue }
        dependencies.insert(dependency)
        if visited.insert(dependency).inserted { pending.append(dependency) }
      }
    }
    return dependencies
  }

  func imageName(_ service: String, config: Value? = nil) -> String {
    (config ?? services[service])?["image"].string ?? "\(name)\(separator)\(service)"
  }

  func explicitPlatform(for config: Value, service: String? = nil) -> String? {
    let inheritsDefault = service.flatMap { dockerBuildDefaultServices?.contains($0) } ?? true
    let defaultPlatform = inheritsDefault ? environment["DOCKER_DEFAULT_PLATFORM"] : nil
    return [config["platform"].string, defaultPlatform]
      .compactMap { $0 }.first { !$0.isEmpty }
  }

  var appleDefaultPlatform: String? {
    environment["CONTAINER_DEFAULT_PLATFORM"].flatMap { $0.isEmpty ? nil : $0 }
  }

  func containerName(_ service: String, index: Int) -> String {
    services[service]?["container_name"].string
      ?? generatedContainerName(service, suffix: String(index), identity: "replica")
  }

  func oneOffName(_ service: String, runID: String) -> String {
    let slug = runID.replacingOccurrences(of: "-", with: "").prefix(12)
    return generatedContainerName(
      service, suffix: "run" + separator + slug, identity: "run\0" + runID)
  }

  private func generatedContainerName(
    _ service: String, suffix: String, identity: String
  ) -> String {
    let stem = [name, service].joined(separator: separator)
    let ending = separator + suffix
    guard stem.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil else {
      return stem + ending
    }
    return GeneratedName.shorten(
      stem, separator: separator, suffix: ending,
      identity: [separator, name, service, identity].joined(separator: "\0"))
  }

  func modelEndpointHash(_ service: String) -> String? {
    guard let modelRunnerEndpoint, !resourceKeys("models", for: [service]).isEmpty else {
      return nil
    }
    return digest(modelRunnerEndpoint.url)
  }

  func serviceHash(_ service: String) throws -> String {
    guard var value = services[service]?.object else {
      throw ComposeError("no such service: \(service)")
    }
    for key in [
      "build", "pull_policy", "pull_refresh_after", "scale", "depends_on", "profiles", "develop",
    ] {
      value[key] = nil
    }
    if value["platform"] == nil,
      let platform = explicitPlatform(for: .null) ?? appleDefaultPlatform
        ?? environment["DOCKER_DEFAULT_PLATFORM"]
    {
      value["platform"] = .string(platform)
    }
    if var deploy = value["deploy"]?.object {
      deploy["replicas"] = nil
      value["deploy"] = deploy.isEmpty ? nil : .object(deploy)
    }
    var resources: Object = [:]
    for kind in ["networks", "volumes", "secrets", "configs"] {
      let keys =
        kind == "networks"
        ? Array(value[kind]?.object.keys ?? Object().keys)
        : (value[kind]?.array ?? []).compactMap { $0["source"].string }
      for key in keys where !model[kind][key].isNull {
        let definition = model[kind][key]
        if kind == "volumes" || kind == "networks" {
          resources[kind + "/" + key] = ["name": definition["name"]]
        } else {
          resources[kind + "/" + key] = definition
        }
        if ["secrets", "configs"].contains(kind), let contents = resourceValue(kind, key) {
          resources[kind + "/" + key + "/content"] = .string(digest(contents))
        }
      }
    }
    for key in resourceKeys("models", for: [service]) {
      resources["models/" + key] = model["models"][key]
      if let modelRunnerEndpoint {
        resources["model-endpoint"] = .string(modelRunnerEndpoint.url)
        if let route = modelRunnerEndpoint.route { resources["model-relay"] = .string(route) }
      }
    }
    let config: Value = ["service": .object(value), "resources": .object(resources)]
    return digest(try config.json())
  }
}

enum GeneratedName {
  static func shorten(
    _ stem: String, separator: String, suffix: String = "", identity: String, maxBytes: Int = 63,
    forceDigest: Bool = false
  ) -> String {
    let original = stem + suffix
    guard forceDigest || original.utf8.count > maxBytes else { return original }
    let ending = separator + digest(identity).prefix(12) + suffix
    let prefix = String(stem.prefix(maxBytes - ending.utf8.count))
      .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return prefix + ending
  }
}

private struct ServicePattern {
  private enum Part {
    case star
    case wildcard
    case literal(Unicode.Scalar)
    case characterClass(negated: Bool, ranges: [(lower: Unicode.Scalar, upper: Unicode.Scalar)])

    func matches(_ scalar: Unicode.Scalar) -> Bool {
      switch self {
      case .star, .wildcard: return true
      case .literal(let expected): return scalar == expected
      case .characterClass(let negated, let ranges):
        return ranges.contains { $0.lower <= scalar && scalar <= $0.upper } != negated
      }
    }
  }

  private let parts: [Part]

  init?(_ pattern: String) {
    var input = Array(pattern.unicodeScalars.reversed())
    func classCharacter() -> Unicode.Scalar? {
      guard let scalar = input.popLast(), scalar != "]", scalar != "-" else { return nil }
      return scalar == "\\" ? input.popLast() : scalar
    }

    var parts: [Part] = []
    while let scalar = input.popLast() {
      switch scalar {
      case "*": parts.append(.star)
      case "?": parts.append(.wildcard)
      case "\\":
        guard let literal = input.popLast() else { return nil }
        parts.append(.literal(literal))
      case "[":
        let negated = input.last == "^"
        if negated { input.removeLast() }
        var ranges: [(Unicode.Scalar, Unicode.Scalar)] = []
        repeat {
          guard let lower = classCharacter() else { return nil }
          if input.last == "-" {
            input.removeLast()
            guard let upper = classCharacter() else { return nil }
            ranges.append((lower, upper))
          } else {
            ranges.append((lower, lower))
          }
        } while input.last != "]"
        input.removeLast()
        parts.append(.characterClass(negated: negated, ranges: ranges))
      default: parts.append(.literal(scalar))
      }
    }
    self.parts = parts
  }

  func matches(_ name: String) -> Bool {
    let scalars = Array(name.unicodeScalars)
    var offsets = [0]
    for part in parts {
      guard let first = offsets.first else { return false }
      if case .star = part {
        offsets = Array(first...scalars.count)
      } else {
        offsets = offsets.compactMap {
          $0 < scalars.count && part.matches(scalars[$0]) ? $0 + 1 : nil
        }
      }
    }
    return offsets.last == scalars.count
  }
}
