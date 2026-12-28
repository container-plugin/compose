enum ArtifactFile {
  case parent
  case environment(required: String)
  case labels

  static func rewrite(
    _ document: Value, include: (ArtifactInclude) throws -> ArtifactInclude,
    transform: (ArtifactFile, String, String) throws -> String
  ) throws -> Value {
    try document.mappingDeclaration { root in
      var result = root
      if !root["include"].isNull {
        result["include"] = try root["include"].mappingDeclaration {
          guard case .array(let items) = $0 else {
            throw ComposeError("include must be a sequence")
          }
          return .array(try items.map { try include(ArtifactInclude($0)).declaration })
        }
      }
      for kind in ["services", "jobs"] where !root[kind].isNull {
        result[kind] = try root[kind].mappingDeclaration { entries in
          var updated = entries
          for (name, entry) in entries.object {
            let key = "\(kind).\(name)"
            updated[name] = try entry.mappingDeclaration { service in
              var value = try service.mappingContainerFiles(key: key, transform: transform)
              if !service["extends"].isNull {
                value["extends"] = try service["extends"].mappingDeclaration { directive in
                  guard !directive["file"].isNull else { return directive }
                  var parent = directive
                  parent["file"] = try directive["file"].mappingFile {
                    try transform(.parent, key, $0)
                  }
                  return parent
                }
              }
              if !service["pre_start"].isNull {
                value["pre_start"] = try service["pre_start"].mappingDeclaration { steps in
                  guard case .array(let items) = steps else {
                    throw ComposeError("\(key).pre_start must be a sequence")
                  }
                  return .array(
                    try items.enumerated().map { index, step in
                      try step.mappingDeclaration { item in
                        try item.mappingContainerFiles(
                          key: "\(key).pre_start[\(index)]", transform: transform)
                      }
                    })
                }
              }
              return value
            }
          }
          return updated
        }
      }
      return result
    }
  }
}

struct ArtifactInclude {
  var paths: [String]
  var directory: String?
  var environmentFiles: [String]

  init(_ input: Value) throws {
    if case .string(let path) = input {
      paths = [path]
      environmentFiles = []
      return
    }
    guard case .object(let fields) = input,
      Set(fields.keys).isSubset(of: ["path", "project_directory", "env_file"])
    else { throw ComposeError("invalid include declaration") }
    paths = try Self.paths(input["path"])
    guard !paths.isEmpty else { throw ComposeError("include requires a path") }
    if !input["project_directory"].isNull {
      guard case .string(let path) = input["project_directory"] else {
        throw ComposeError("expected include.project_directory to be a path")
      }
      directory = path.isEmpty ? nil : path
    }
    environmentFiles = input["env_file"].isNull ? [] : try Self.paths(input["env_file"])
  }

  var environmentSources: [String]? {
    environmentSources { $0 }
  }

  func environmentSources(expanding expand: (String) throws -> String) rethrows
    -> [String]?
  {
    guard !environmentFiles.isEmpty else { return nil }
    return try environmentFiles.map(expand).filter { $0 != "/dev/null" }
  }

  var declaration: Value {
    var fields: Object = ["path": .array(paths.map(Value.string))]
    if let directory { fields["project_directory"] = .string(directory) }
    if !environmentFiles.isEmpty {
      fields["env_file"] = .array(environmentFiles.map(Value.string))
    }
    return .object(fields)
  }

  private static func paths(_ value: Value) throws -> [String] {
    let list: [Value]
    if case .array(let paths) = value { list = paths } else { list = [value] }
    return try list.map {
      guard case .string(let path) = $0 else {
        throw ComposeError("expected an include file path")
      }
      return path
    }
  }
}

extension Value {
  fileprivate func mappingContainerFiles(
    key: String, transform: (ArtifactFile, String, String) throws -> String
  ) throws -> Value {
    var value = self
    for field in ["env_file", "label_file"] where !self[field].isNull {
      value[field] = try self[field].mappingFileList { path, required in
        try transform(field == "env_file" ? .environment(required: required) : .labels, key, path)
      }
    }
    return value
  }

  fileprivate func mappingDeclaration(_ transform: (Value) throws -> Value) rethrows -> Value {
    switch self {
    case .overrideValue(let value): return .overrideValue(try value.mappingDeclaration(transform))
    case .reset: return .reset(.null)
    default: return try transform(self)
    }
  }

  fileprivate func mappingFile(_ transform: (String) throws -> String) throws -> Value {
    try mappingDeclaration { value in
      guard case .string(let name) = value else { throw ComposeError("expected a file path") }
      return .string(try transform(name))
    }
  }

  fileprivate func mappingFileList(_ transform: (String, String) throws -> String) throws -> Value {
    try mappingDeclaration { value in
      switch value {
      case .array(let list): return .array(try list.map { try $0.mappingFileList(transform) })
      case .object(var fields):
        guard let path = fields["path"] else { throw ComposeError("expected env_file.path") }
        let required = fields["required"]?.string ?? "true"
        fields["path"] = try path.mappingFile { try transform($0, required) }
        return .object(fields)
      default: return try value.mappingFile { try transform($0, "true") }
      }
    }
  }
}
