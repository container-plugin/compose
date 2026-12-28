import Foundation

// Compose skips schema validation for --variables but still canonicalizes the merged model.
struct VariableModel {
  let options: Options
  let directory: URL

  static func prepare(_ document: Value) throws -> Value {
    func prepare(_ value: Value, _ transform: (Value) throws -> Value) rethrows -> Value {
      switch value {
      case .reset: return value
      case .overrideValue(let replacement): return .overrideValue(try transform(replacement))
      default: return try transform(value)
      }
    }
    var result = document.object
    for kind in ["services", "jobs"] {
      guard let declaration = result[kind] else { continue }
      result[kind] = try prepare(declaration) { value in
        guard case .object(let entries) = value else {
          throw ComposeError("\(kind) must be a mapping")
        }
        var workloads: Object = [:]
        for (name, entry) in entries {
          workloads[name] = try prepare(entry) { workload in
            if workload.isNull { return workload }
            guard case .object(var fields) = workload else {
              throw ComposeError("\(kind).\(name) must be a mapping")
            }
            func prepareLists(_ fields: inout Object, keys: [String]) {
              for key in keys {
                guard let field = fields[key] else { continue }
                fields[key] = prepare(field) { value in
                  switch value {
                  case .string: return .array([value])
                  case .bool, .int, .double: return .array([])
                  default: return value
                  }
                }
              }
            }
            prepareLists(&fields, keys: ["environment", "labels", "annotations", "sysctls"])
            for (key, lists) in [("build", ["args", "labels"]), ("deploy", ["labels"])] {
              if case .object(var nested) = fields[key] {
                prepareLists(&nested, keys: lists)
                fields[key] = .object(nested)
              }
            }
            if fields["extends"] == .null {
              throw ComposeError("\(kind).\(name).extends requires a name")
            }
            return .object(fields)
          }
        }
        return .object(workloads)
      }
    }
    return .object(result)
  }

  private var normalize: Bool { !options.has("no-normalize") }

  func canonicalize(_ model: inout Object) throws {
    for kind in ["services", "jobs"] {
      guard case .object(var entries) = model[kind] else { continue }
      for (name, entry) in entries {
        let path = "\(kind).\(name)"
        if entry.isNull && !normalize { continue }
        guard case .object(var fields) = entry else {
          throw ComposeError("\(path) must be a mapping")
        }
        try canonicalizeWorkload(&fields, at: path)
        if kind == "services", case .array(let hooks) = fields["pre_start"] {
          let base = Normalization.inheritedContainerFields(fields)
          let field = Normalization(
            path: "\(path).pre_start.[]", directory: directory, options: options, environment: [:])
          fields["pre_start"] = .array(
            try hooks.map { hook in
              guard case .object(var settings) = hook else { return hook }
              try canonicalizeContainerFields(&settings, at: field.path, initStep: true)
              let declaration = Value.object(settings)
              let merged =
                normalize
                ? try ComposeMerge.inherit(
                  base, in: declaration, canonicalEntry: field.canonicalInheritedEntry)
                : declaration
              return try canonicalizeInitMounts(merged, at: field)
            })
        }
        entries[name] = .object(fields)
      }
      model[kind] = .object(entries)
    }
  }

  private func canonicalizeWorkload(_ fields: inout Object, at path: String) throws {
    for key in ["depends_on", "networks", "models"] {
      guard let names = fields[key] else { continue }
      switch names {
      case .array(let entries):
        var mapped: Object = [:]
        for name in entries {
          guard case .string(let keyName) = name else {
            throw ComposeError("\(path).\(key) must contain names")
          }
          mapped[keyName] = key == "depends_on" ? .object([:]) : .null
        }
        fields[key] = .object(mapped)
      case .object(let entries):
        if key == "depends_on" {
          for (name, definition) in entries {
            guard case .object = definition else {
              throw ComposeError("\(path).depends_on.\(name) must be a mapping")
            }
          }
        }
      default:
        if key == "depends_on"
          || (key == "networks" && normalize && fields["provider"] == nil
            && fields["network_mode"] == nil)
        {
          throw ComposeError("\(path).\(key) must be a mapping or a list of names")
        }
      }
    }
    if let build = fields["build"] {
      switch build {
      case .string, .object: break
      default: throw ComposeError("\(path).build must be a context or mapping")
      }
      let field = Normalization(
        path: "\(path).build", directory: directory, options: options, environment: [:])
      if let ssh = build.object["ssh"] {
        fields["build"]?["ssh"] = try field.at("ssh").ssh(ssh)
      }
      if let contexts = build.object["additional_contexts"] {
        fields["build"]?["additional_contexts"] = try field.at("additional_contexts")
          .additionalContexts(contexts)
      }
    }
    if !options.has("no-path-resolution") {
      for rule in fields["develop"]?["watch"].array ?? [] {
        if let value = rule.object["path"] {
          try validatePath(value, at: "\(path).develop.watch.[].path")
        }
      }
    }
    try canonicalizeContainerFields(&fields, at: path, initStep: false)
    try canonicalizeMounts(&fields, at: path)
    for key in ["links", "volumes_from"] where normalize || key == "links" {
      guard let values = fields[key] else { continue }
      guard case .array(let items) = values else {
        if normalize { throw ComposeError("\(path).\(key) must be a list") }
        continue
      }
      for item in items {
        guard case .string = item else { throw ComposeError("\(path).\(key) must contain strings") }
      }
    }
    if normalize {
      for key in ["network_mode", "ipc", "pid", "uts", "cgroup"] where fields[key] != nil {
        guard case .string = fields[key] else {
          throw ComposeError("\(path).\(key) must be a string")
        }
      }
    }
  }

  private func validatePath(_ value: Value, at path: String) throws {
    switch value {
    case .string: break
    case .array(let items):
      for item in items { try validatePath(item, at: path) }
    default: throw ComposeError("\(path) must be a string")
    }
  }

  private func canonicalizeInitMounts(_ hook: Value, at field: Normalization) throws -> Value {
    var result = hook.object
    let volumes = field.at("volumes")
    for key in ["volumes", "configs", "secrets", "devices"] {
      func canonicalize(_ mount: Value) throws -> Value {
        switch mount {
        case .string(let shorthand):
          if key == "devices" { return try field.at(key).canonicalDevice(mount) }
          if key == "volumes" {
            return (try? volumes.shortVolume(shorthand)).map(Value.object) ?? mount
          }
          return mount
        case .object(let fields):
          if key == "volumes", let bind = fields["bind"] {
            _ = try volumes.at("bind").mapping(bind)
          }
          return mount
        default:
          throw field.at(key).error("requires a mount string or mapping")
        }
      }
      switch result[key] {
      case .array(let mounts): result[key] = .array(try mounts.map(canonicalize))
      case .object(let mounts): result[key] = .object(try mounts.mapValues(canonicalize))
      default: break
      }
    }
    try validateBindSources(result["volumes"] ?? .null, at: volumes.path)
    return .object(result)
  }

  private func validateBindSources(_ volumes: Value, at path: String) throws {
    guard !options.has("no-path-resolution") else { return }
    for mount in volumes.array + volumes.object.values where mount["type"] == "bind" {
      if mount.object["source"] == nil || mount["source"] == "" {
        throw ComposeError("\(path): bind source must not be empty")
      }
    }
  }

  private func canonicalizeMounts(_ fields: inout Object, at path: String) throws {
    if let volumes = fields["volumes"] {
      try validateBindSources(volumes, at: "\(path).volumes")
      if normalize {
        guard case .array = volumes else { throw ComposeError("\(path).volumes must be a list") }
      }
      let field = Normalization(
        path: path + ".volumes", directory: directory, options: options, environment: [:])
      for mount in volumes.array + volumes.object.values {
        switch mount {
        case .string(let text):
          _ = try field.shortVolume(text)
        case .object(let mapping):
          guard case .string = mapping["target"] else {
            throw field.error("requires a mount target")
          }
          if normalize, let bind = mapping["bind"] { _ = try field.at("bind").mapping(bind) }
        default:
          throw field.error("requires a mount string or mapping")
        }
      }
    }
    for key in ["configs", "secrets", "devices"] {
      guard let mounts = fields[key] else { continue }
      for mount in mounts.array + mounts.object.values {
        switch mount {
        case .string: break
        case .object(let fields):
          if let target = fields["target"], case .string = target { continue }
          if key != "devices", fields["target"] == nil { continue }
          throw ComposeError("\(path).\(key) requires a string mount target")
        default: throw ComposeError("\(path).\(key) requires a mount string or mapping")
        }
      }
    }
    if let devices = fields["devices"] {
      let field = Normalization(
        path: path + ".devices", directory: directory, options: options, environment: [:])
      switch devices {
      case .array(let values): fields["devices"] = .array(try values.map(field.canonicalDevice))
      case .object(let values):
        fields["devices"] = .object(try values.mapValues(field.canonicalDevice))
      default: break
      }
    }
  }

  private func canonicalizeContainerFields(
    _ fields: inout Object, at path: String, initStep: Bool
  ) throws {
    if let files = fields["env_file"] {
      switch files {
      case .string: break
      case .array(let entries):
        for (index, file) in entries.enumerated() {
          guard case .object(let entry) = file else { continue }
          if initStep && (options.has("no-path-resolution") || entry["path"] == nil) { continue }
          guard case .string = entry["path"] else {
            throw ComposeError("\(path).env_file[\(index)] requires a path")
          }
        }
      default: throw ComposeError("\(path).env_file must be a path or list")
      }
    }
    if let labels = fields["label_file"], !options.has("no-path-resolution") {
      for file in labels.array + labels.object.values {
        try validatePath(file, at: "\(path).label_file.[]")
      }
      if case .object(let entries) = labels { fields["label_file"] = .array(Array(entries.values)) }
    }
    for (name, limit) in fields["ulimits"]?.object ?? [:] {
      switch limit {
      case .string, .int, .object: continue
      default: throw ComposeError("\(path).ulimits.\(name) must be a number or mapping")
      }
    }
    if let gpus = fields["gpus"] {
      switch gpus {
      case .string: fields["gpus"] = [["count": "all"]]
      case .array: break
      default: throw ComposeError("\(path).gpus must be a string or list")
      }
    }
  }
}
