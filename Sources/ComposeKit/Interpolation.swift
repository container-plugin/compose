struct Interpolation {
  struct Variable {
    var defaultValue = ""
    var presenceValue = ""
    var required = false

    func merging(_ other: Self) -> Self {
      Self(
        defaultValue: defaultValue.isEmpty ? other.defaultValue : defaultValue,
        presenceValue: presenceValue.isEmpty ? other.presenceValue : presenceValue,
        required: required || other.required)
    }
  }

  private enum Operator: Unicode.Scalar {
    case fallback = "-"
    case alternate = "+"
    case required = "?"
  }

  private let lookup: (String) -> String?
  private let cli: AppleCLI
  // Compose compares names byte for byte. Swift String keys would merge K with U+212A.
  private var references: [[UInt8]: Variable] = [:]

  init(environment: [String: String], cli: AppleCLI = AppleCLI()) {
    self.init(lookup: { environment[exactName: $0] }, cli: cli)
  }

  init(lookup: @escaping (String) -> String?, cli: AppleCLI = AppleCLI()) {
    self.lookup = lookup
    self.cli = cli
  }

  static func variables(in model: Value) -> [(key: String, value: Variable)] {
    var result: [[UInt8]: Variable] = [:]
    func collect(_ value: Value) {
      switch value {
      case .string(let text) where text.utf8.contains(36):
        // A braced match can consume later expressions on the same line only.
        for line in text.unicodeScalars.split(separator: "\n") {
          var scanner = Self(lookup: { _ in nil })
          _ = try? scanner.expand(line, evaluate: false, depth: 0)
          result.merge(scanner.references) { $0.merging($1) }
        }
      case .array(let items):
        for item in items { collect(item) }
      case .object(let fields):
        for (_, field) in fields.sorted(by: { $0.key < $1.key }) { collect(field) }
      case .reset(let value), .overrideValue(let value):
        collect(value)
      default:
        break
      }
    }
    collect(model)
    return result.sorted { $0.key.lexicographicallyPrecedes($1.key) }
      .map { (String(decoding: $0.key, as: UTF8.self), $0.value) }
  }

  mutating func expand(_ value: Value) throws -> Value {
    try expand(value, path: "")
  }

  private mutating func expand(
    _ value: Value, path: String, serviceFieldPath: [String]? = nil
  ) throws -> Value {
    switch value {
    case .string(let string):
      do {
        let expanded = try expandString(string)
        return try Self.deploymentScalar(expanded, at: serviceFieldPath)
      } catch {
        guard !path.isEmpty else { throw error }
        throw ComposeError("error while interpolating \(path): \(error)")
      }
    case .array(let elements):
      return .array(
        try elements.enumerated().map { index, element in
          try expand(element, path: "\(path)[\(index)]")
        })
    case .object(let fields):
      var expanded: Object = [:]
      for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
        let childPath = path.isEmpty ? key : "\(path).\(key)"
        let serviceFields = path == "services" ? [] : serviceFieldPath.map { $0 + [key] }
        expanded[key] = try expand(value, path: childPath, serviceFieldPath: serviceFields)
      }
      return .object(expanded)
    case .reset(let element):
      return .reset(try expand(element, path: path))
    case .overrideValue(let element):
      return .overrideValue(try expand(element, path: path, serviceFieldPath: serviceFieldPath))
    default:
      return value
    }
  }

  private static func deploymentScalar(_ text: String, at field: [String]?) throws -> Value {
    guard let field else { return .string(text) }
    switch field {
    case ["scale"], ["deploy", "replicas"],
      ["deploy", "placement", "max_replicas_per_node"],
      ["deploy", "restart_policy", "max_attempts"],
      ["deploy", "update_config", "parallelism"], ["deploy", "rollback_config", "parallelism"]:
      guard let value = Int(text) else { throw ComposeError("expected an integer") }
      return .int(value)
    case ["deploy", "update_config", "max_failure_ratio"],
      ["deploy", "rollback_config", "max_failure_ratio"]:
      guard let value = Double(text), value.isFinite else {
        throw ComposeError("expected a finite number")
      }
      return .double(value)
    default:
      return .string(text)
    }
  }

  mutating func expandString(_ text: String) throws -> String {
    guard text.utf8.contains(36) else { return text }
    return try expand(text.unicodeScalars[...], evaluate: true, depth: 0)
  }

  private mutating func expand(
    _ text: String.UnicodeScalarView.SubSequence, evaluate: Bool, depth: Int
  ) throws -> String {
    guard depth < 128 else { throw ComposeError("variable interpolation is nested too deeply") }
    var cursor = text.startIndex
    var result = ""
    while cursor < text.endIndex {
      let character = text[cursor]
      text.formIndex(after: &cursor)
      guard character == "$", cursor < text.endIndex else {
        if evaluate { result.unicodeScalars.append(character) }
        continue
      }
      if text[cursor] == "$" {
        text.formIndex(after: &cursor)
        if evaluate { result.append("$") }
      } else if text[cursor] == "{" {
        text.formIndex(after: &cursor)
        let expressionStart = cursor
        do {
          let replacement = try expandBrace(
            in: text, cursor: &cursor, evaluate: evaluate, depth: depth)
          result.append(replacement)
        } catch is ComposeError where !evaluate {
          cursor = expressionStart
          references[[]] = Variable()
        }
      } else if Self.isNameStart(text[cursor]) {
        let name = Self.readName(in: text, cursor: &cursor)
        if evaluate {
          result.append(lookupDirect(name))
        } else {
          record(name)
        }
      } else if evaluate {
        result.append("$")
      }
    }
    return result
  }

  private mutating func expandBrace(
    in text: String.UnicodeScalarView.SubSequence,
    cursor: inout String.Index,
    evaluate: Bool,
    depth: Int
  ) throws -> String {
    let start = cursor
    let name = Self.readName(in: text, cursor: &cursor)
    guard !name.isEmpty, cursor < text.endIndex else { throw Self.invalidExpression(name) }
    if text[cursor] == "}" {
      text.formIndex(after: &cursor)
      if evaluate { return lookupDirect(name) }
      record(name)
      return ""
    }

    let testEmpty = text[cursor] == ":"
    if testEmpty { text.formIndex(after: &cursor) }
    guard cursor < text.endIndex, let operation = Operator(rawValue: text[cursor]) else {
      throw Self.invalidExpression(name)
    }
    text.formIndex(after: &cursor)
    guard let end = Self.argumentEnd(in: text, from: cursor) else {
      throw Self.invalidExpression(name)
    }
    let argument = text[cursor..<end]
    cursor = end
    text.formIndex(after: &cursor)
    if !evaluate {
      if !name.utf8.allSatisfy({ $0 < 128 }) {
        record(String(text[start..<end]))
        return ""
      }
      _ = try expand(argument, evaluate: false, depth: depth + 1)
      record(name, operation: operation, argument: String(argument))
      return ""
    }

    let value = lookup(name)
    let present = value != nil && (!testEmpty || value != "")
    guard operation == .alternate ? present : !present else {
      return operation == .alternate ? "" : value ?? ""
    }
    let expanded = try expand(argument, evaluate: true, depth: depth + 1)
    if operation == .required {
      let reason = expanded.isEmpty ? "" : ": \(expanded)"
      throw ComposeError("required variable \(name) is missing a value\(reason)")
    }
    return expanded
  }

  private static func argumentEnd(
    in text: String.UnicodeScalarView.SubSequence, from start: String.Index
  ) -> String.Index? {
    var cursor = start
    var depth = 0
    var lastClosing: String.Index?
    while cursor < text.endIndex, text[cursor] != "\n" {
      if text[cursor] == "}" {
        if depth == 0 { return cursor }
        depth -= 1
        lastClosing = cursor
      } else if text[cursor] == "{" {
        // Compose skips the character immediately after an opening brace when balancing.
        depth += 1
        text.formIndex(after: &cursor)
        if cursor == text.endIndex || text[cursor] == "\n" { break }
        if text[cursor] == "}" { lastClosing = cursor }
      }
      text.formIndex(after: &cursor)
    }
    return lastClosing
  }

  private mutating func record(_ name: String, operation: Operator? = nil, argument: String = "") {
    let latest = Variable(
      defaultValue: operation == .fallback ? argument : "",
      presenceValue: operation == .alternate ? argument : "",
      required: operation == .required)
    // compose-go matches folded names, then splits at the first non-ASCII operator.
    let prefix = name.utf8.prefix { $0 < 128 }
    let key = prefix.isEmpty ? Array(name.utf8) : Array(prefix)
    references[key] = latest.merging(references[key, default: Variable()])
  }

  private func lookupDirect(_ name: String) -> String {
    if let value = lookup(name) { return value }
    let message = "The \"\(name)\" variable is not set. Defaulting to a blank string."
    cli.progressWarning(message, resource: .compose, text: message)
    return ""
  }

  private static func invalidExpression(_ name: String) -> ComposeError {
    let subject = name.isEmpty ? "" : " for \(name)"
    return ComposeError(
      "invalid interpolation format\(subject). Escape literal dollar signs with $$.")
  }

  private static func readName(
    in text: String.UnicodeScalarView.SubSequence, cursor: inout String.Index
  ) -> String {
    guard cursor < text.endIndex, isNameStart(text[cursor]) else { return "" }
    let start = cursor
    text.formIndex(after: &cursor)
    while cursor < text.endIndex {
      let scalar = text[cursor]
      guard isNameStart(scalar) || ("0"..."9").contains(scalar) else { break }
      text.formIndex(after: &cursor)
    }
    return String(text[start..<cursor])
  }

  private static func isNameStart(_ scalar: Unicode.Scalar) -> Bool {
    scalar == "_" || ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar)
      || scalar == "\u{017f}" || scalar == "\u{212a}"
  }
}

extension Dictionary where Key == String, Value == String {
  subscript(exactName name: String) -> String? {
    guard let index = index(forKey: name), self[index].key.utf8.elementsEqual(name.utf8) else {
      return nil
    }
    return self[index].value
  }
}
