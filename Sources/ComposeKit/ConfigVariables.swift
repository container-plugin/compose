import Foundation
import Yams

enum ConfigVariables {
  static func render(_ options: Options) async throws {
    let requestedFormat = options.value("format") ?? ""
    let format = requestedFormat.lowercased()
    guard requestedFormat == "yaml" || ["", "table", "pretty", "json"].contains(format) else {
      throw ComposeError("config --variables --format expects yaml, json, table, or pretty")
    }

    var loading = options
    loading.flags["no-interpolate"] = []
    let project = try await ProjectLoader(options: loading).load()
    if !options.arguments.isEmpty {
      let message =
        "service filtering is not applied when --variables is set, variables from the full model will be rendered"
      AppleCLI(options: options).progressWarning(message, resource: .compose, text: message)
    }
    let entries = Interpolation.variables(in: project.model)
    let output: String
    switch format {
    case "json": output = try json(entries)
    case "yaml":
      if options.has("quiet") { return }
      output = try yaml(entries)
    default: output = table(entries)
    }
    FileHandle.standardOutput.write(Data(output.utf8))
  }

  private static func yaml(_ entries: [(key: String, value: Interpolation.Variable)]) throws
    -> String
  {
    func string(_ value: String) -> Node {
      let legacyBoolean = ["y", "n", "yes", "no", "on", "off"].contains(value.lowercased())
      let implicitTag = Node(value, .implicit, .plain).tag.rawValue
      let quote = value.isEmpty || legacyBoolean || implicitTag != Tag.Name.str.rawValue
      return Node(value, Tag(.str), quote ? .doubleQuoted : .any)
    }
    let records = entries.map { name, variable in
      (
        string(name),
        Node([
          (string("name"), string(name)),
          (string("defaultvalue"), string(variable.defaultValue)),
          (string("presencevalue"), string(variable.presenceValue)),
          (string("required"), Node(String(variable.required), Tag(.bool))),
        ])
      )
    }
    return try Yams.serialize(node: Node(records), indent: 4, width: -1, allowUnicode: true)
  }

  private static func json(_ entries: [(key: String, value: Interpolation.Variable)]) throws
    -> String
  {
    if entries.isEmpty { return "{}\n\n" }
    let blocks = try entries.map { name, variable in
      let encodedName = try jsonString(name)
      let defaultValue = try jsonString(variable.defaultValue)
      let presenceValue = try jsonString(variable.presenceValue)
      return """
            \(encodedName): {
                "Name": \(encodedName),
                "DefaultValue": \(defaultValue),
                "PresenceValue": \(presenceValue),
                "Required": \(variable.required)
            }
        """
    }
    return "{\n" + blocks.joined(separator: ",\n") + "\n}\n\n"
  }

  private static func jsonString(_ value: String) throws -> String {
    try Value.string(value).json()
      .replacingOccurrences(of: "\u{2028}", with: #"\u2028"#)
      .replacingOccurrences(of: "\u{2029}", with: #"\u2029"#)
  }

  private static func table(_ entries: [(key: String, value: Interpolation.Variable)]) -> String {
    let header = ["NAME", "REQUIRED", "DEFAULT VALUE", "ALTERNATE VALUE"]
    let rows =
      [header]
      + entries.map { name, variable in
        [name, String(variable.required), variable.defaultValue, variable.presenceValue]
      }
    let widths = header.indices.dropLast().map { column in
      max(20, (rows.map { $0[column].unicodeScalars.count }.max() ?? 0) + 3)
    }
    return rows.map { row in
      let padded = zip(row, widths).map { cell, width in
        cell + String(repeating: " ", count: width - cell.unicodeScalars.count)
      }
      return padded.joined() + row[3] + "\n"
    }.joined()
  }
}
