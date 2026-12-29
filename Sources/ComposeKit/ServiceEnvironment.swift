import Foundation

enum ServiceEnvironment {
  enum Source {
    case service, initStep, jobDeclaration
  }

  private struct EnvFile {
    let path: String
    let required: Bool
    let format: String

    init(_ value: Value) throws {
      guard case .string(let path) = value["path"] else {
        throw ComposeError("an env_file mapping requires a path")
      }
      self.path = path
      switch value["required"].string?.lowercased() {
      case "true", "yes", "y", "on": required = true
      case "false", "no", "n", "off": required = false
      default: throw ComposeError("env_file required must be a boolean")
      }
      format = value["format"].string ?? ""
    }

    var rendered: Value {
      var fields: Object = [:]
      if !path.isEmpty { fields["path"] = .string(path) }
      if !required { fields["required"] = false }
      if !format.isEmpty { fields["format"] = .string(format) }
      return .object(fields)
    }
  }

  static func canonicalizeFiles(in fields: inout Object, directory: URL, options: Options) throws {
    func path(_ name: String) -> Value {
      .string(
        name.isEmpty || options.has("no-path-resolution")
          ? name : absolutePath(name, relativeTo: directory))
    }
    if let files = fields["env_file"] {
      fields["env_file"] = .array(
        try entries(files).map { entry in
          if case .string(let name) = entry { return ["path": path(name), "required": true] }
          guard case .string(let name) = entry["path"] else {
            throw ComposeError("an env_file mapping requires a path")
          }
          var file = entry.object
          file["path"] = path(name)
          if file["required"] == nil { file["required"] = true }
          return .object(file)
        })
    }
    if let files = fields["label_file"] {
      fields["label_file"] = .array(
        try entries(files).map { entry in
          guard case .string(let name) = entry else {
            throw ComposeError("label_file entries must be paths")
          }
          return path(name)
        })
    }
  }

  static func resolve(
    _ service: Value, directory: URL, environment: [String: String], options: Options,
    source: Source = .service, recordInput: (URL) -> Void = { _ in }
  ) throws -> Value {
    var fields = service.object
    try canonicalizeFiles(in: &fields, directory: directory, options: options)
    if options.rendersUninterpolatedModel { return .object(fields) }
    let readEnvFiles = source != .jobDeclaration && !options.has("no-env-resolution")
    let envFiles = try (fields["env_file"]?.array ?? []).map(EnvFile.init)
    let labelPaths = fields["label_file"]?.strings ?? []
    fields["env_file"] = readEnvFiles || envFiles.isEmpty ? nil : .array(envFiles.map(\.rendered))
    if labelPaths.isEmpty { fields["label_file"] = nil }

    let explicit = try mapping(fields["environment"], field: "environment", bareValue: .null)
    let resolveBareNames =
      readEnvFiles
      || (source != .initStep
        && (!options.has("no-normalize") || !service["environment"].array.isEmpty))
    var resolved: Object = [:]
    var lookup = environment
    for (name, value) in explicit {
      let resolvedValue =
        value.isNull && resolveBareNames
        ? environment[exactName: name].map(Value.string) ?? .null : value
      resolved[name] = resolvedValue
      if lookup[name] == nil { lookup[name] = resolvedValue.string }
    }

    var fileEnvironment: [String: String] = [:]
    if readEnvFiles {
      for file in envFiles {
        if file.path.isEmpty {
          if file.required { throw ComposeError("env file path is empty") }
          continue
        }
        fileEnvironment.merge(
          try DotEnv.load(
            URL(fileURLWithPath: file.path),
            environment: lookup,
            previous: fileEnvironment,
            format: file.format,
            required: file.required,
            kind: "env file",
            recordInput: recordInput
          ),
          uniquingKeysWith: { _, latest in latest }
        )
      }
    }
    resolved.merge(
      fileEnvironment.mapValues(Value.string), uniquingKeysWith: { explicit, _ in explicit })
    fields["environment"] = resolved.isEmpty ? nil : .object(resolved)

    var labels: [String: String] = [:]
    for name in labelPaths where source != .jobDeclaration {
      guard !name.isEmpty else { throw ComposeError("label file path is empty") }
      labels.merge(
        try DotEnv.load(
          URL(fileURLWithPath: name), environment: labels, kind: "label file",
          recordInput: recordInput),
        uniquingKeysWith: { _, latest in latest }
      )
    }
    var allLabels = labels.mapValues(Value.string)
    allLabels.merge(
      try mapping(fields["labels"], field: "labels", bareValue: .string("")),
      uniquingKeysWith: { _, explicit in explicit }
    )
    fields["labels"] = allLabels.isEmpty ? nil : .object(allLabels)
    return .object(fields)
  }

  static func declarations(
    _ value: Value, from environment: [String: String], buildArgs: Bool = false
  ) -> Value {
    switch value {
    case .array(let entries):
      let resolved = entries.compactMap { item -> Value? in
        guard let name = item.string, !name.contains("=") else { return item }
        if let value = environment[exactName: name] { return .string("\(name)=\(value)") }
        return buildArgs ? nil : item
      }
      return .array(resolved)
    case .object(var entries):
      for (key, value) in entries where value.isNull {
        if let resolved = environment[exactName: key] { entries[key] = .string(resolved) }
      }
      return .object(buildArgs ? entries.filter { !$0.value.isNull } : entries)
    default: return value
    }
  }

  private static func entries(_ value: Value?) -> [Value] {
    switch value {
    case nil, .some(.null): []
    case .some(.array(let entries)): entries
    case .some(let entry): [entry]
    }
  }

  private static func mapping(_ value: Value?, field: String, bareValue: Value) throws -> Object {
    switch value {
    case nil, .some(.null):
      return [:]
    case .some(.object(let fields)):
      return try fields.mapValues { value in
        if value.isNull { return bareValue }
        guard let string = value.assignmentText else {
          throw ComposeError("\(field) values must be scalars")
        }
        return .string(string)
      }
    case .some(.array(let entries)):
      var fields: Object = [:]
      for entry in entries {
        guard let entry = entry.string else {
          throw ComposeError("\(field) entries must be key or key=value strings")
        }
        let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = String(pair[0])
        if field == "environment", key.last?.isWhitespace == true {
          throw ComposeError("environment variable \(key) is declared with a trailing space")
        }
        fields[key] = pair.count == 2 ? .string(String(pair[1])) : bareValue
      }
      return fields
    default:
      throw ComposeError("\(field) must be a mapping or list")
    }
  }
}
