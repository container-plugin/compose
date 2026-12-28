struct ExecEnvironment {
  private let entries: [(name: String, value: String?)]

  init(_ fields: Object, path: String) throws {
    entries = try fields.sorted { $0.key < $1.key }.map { name, entry in
      guard !name.isEmpty, !name.contains("="), !name.utf8.contains(0),
        entry.isNull || entry.string?.utf8.contains(0) == false
      else { throw ComposeError("\(path) contains an invalid environment entry") }
      return (name, entry.string)
    }
  }

  init(_ flags: [String], environment: [String: String]) throws {
    var fields: Object = [:]
    for assignment in flags {
      let pair = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let name = String(pair[0])
      let value = pair.count == 2 ? String(pair[1]) : environment[exactName: name]
      fields[name] = value.map(Value.string) ?? .null
    }
    try self.init(fields, path: "exec --env")
  }

  func invocation(for container: ContainerRecord, options: [String], command: [String]) -> [String]
  {
    let inherited = Dictionary(
      grouping: container.raw["configuration"]["initProcess"]["environment"].strings,
      by: { String($0.prefix { $0 != "=" }) })
    var flags = ["exec"] + options
    for (name, value) in entries {
      if let existing = inherited[name] {
        if let value, existing.count == 1, existing[0].utf8.elementsEqual("\(name)=\(value)".utf8) {
          continue
        }
        // Apple CLI appends duplicate keys. Replace them in the process configuration instead.
        flags[0] = NativeCommand.exec.rawValue
        if value == nil { flags.append("--unset-env=\(name)") }
      }
      if let value {
        let assignment = "\(name)=\(value)"
        flags += name.hasPrefix("-") ? ["--env=\(assignment)"] : ["--env", assignment]
      }
    }
    return flags + [container.id] + command
  }
}
