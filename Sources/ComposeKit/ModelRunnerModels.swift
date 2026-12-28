import Foundation

struct ModelDeclaration {
  let name: String
  let reference: String
  let contextSize: Int32?
  let runtimeFlags: [String]
  let canonicalReference: String

  init(_ value: Value, name: String) throws {
    guard case .string(let reference) = value["model"],
      let canonical = Self.canonical(reference)
    else {
      throw ComposeError("models.\(name).model must be a valid model reference")
    }
    self.name = name
    self.reference = reference
    canonicalReference = canonical
    if value["context_size"].isNull {
      contextSize = nil
    } else {
      guard let count = value["context_size"].int, let size = Int32(exactly: count), size >= 0
      else {
        throw ComposeError("models.\(name).context_size must be a non-negative 32-bit integer")
      }
      contextSize = size == 0 ? nil : size
    }
    runtimeFlags = try value["runtime_flags"].array.map { flag in
      guard case .string(let argument) = flag, !argument.utf8.contains(0) else {
        throw ComposeError("invalid models.\(name).runtime_flags argument")
      }
      return argument
    }
  }

  static func canonical(_ reference: String) -> String? {
    if let match = reference.wholeMatch(
      of:
        #/(?<host>[^/]+)\/(?<organization>[a-zA-Z0-9][a-zA-Z0-9_.-]*)\/(?<repo>[a-zA-Z0-9][a-zA-Z0-9_.-]*)(?::(?<tag>[a-zA-Z0-9_][a-zA-Z0-9_.-]*))?/#
    ),
      ["hf.co", "huggingface.co"].contains(match.host.lowercased())
    {
      return
        "huggingface.co/\(match.organization.lowercased())/\(match.repo.lowercased()):\(match.tag ?? "latest")"
    }
    guard let target = try? ImageTarget(reference, platform: nil) else { return nil }
    if let at = reference.firstIndex(of: "@") {
      return target.qualifiedName(keepingTag: false) + reference[at...]
    }
    return target.qualifiedName(keepingTag: true)
  }
}

extension Project {
  func modelDeclarations(for workloads: [Value]) throws -> [ModelDeclaration] {
    let keys = Set(workloads.flatMap { $0["models"].object.keys })
    var declarations: [String: ModelDeclaration] = [:]
    for key in keys.sorted() {
      let declaration = try modelDeclaration(key)
      if let existing = declarations[declaration.canonicalReference] {
        guard existing.contextSize == declaration.contextSize,
          existing.runtimeFlags == declaration.runtimeFlags
        else { throw ComposeError("conflicting settings for model \(declaration.reference)") }
      } else {
        declarations[declaration.canonicalReference] = declaration
      }
    }
    return declarations.values.sorted { $0.canonicalReference < $1.canonicalReference }
  }

  func modelEnvironment(for workload: Value) throws -> [String: String] {
    var variables: [String: String] = [:]
    for (key, binding) in workload["models"].object.sorted(by: { $0.key < $1.key }) {
      let model = try modelDeclaration(key)
      let prefix = key.uppercased().replacingOccurrences(of: "-", with: "_")
      let name = try modelVariable(binding, field: "model_var", fallback: prefix + "_MODEL")
      let url = try modelVariable(binding, field: "endpoint_var", fallback: prefix + "_URL")
      variables[name] = model.reference
      if let modelRunnerEndpoint {
        variables[url] =
          workload["provider"].isNull
          ? modelRunnerEndpoint.guestURL : modelRunnerEndpoint.url
      }
    }
    return variables
  }

  private func modelDeclaration(_ key: String) throws -> ModelDeclaration {
    guard let entry = model["models"].object[key] else {
      throw ComposeError("undefined model \(key)")
    }
    return try ModelDeclaration(entry, name: key)
  }

  private func modelVariable(_ binding: Value, field: String, fallback: String) throws -> String {
    guard let name = binding[field].string, !name.isEmpty else { return fallback }
    guard !name.contains("="), !name.utf8.contains(0) else {
      throw ComposeError("invalid model environment variable in \(field)")
    }
    return name
  }
}
