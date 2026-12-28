import Foundation

/// Dockerfile metadata expands the container environment without invoking a shell.
struct CommitWords {
  private var input: Substring
  private let environment: [String: String]
  private let invalid: ComposeError

  init(_ source: String, environment: [String: String], invalid: ComposeError) {
    input = source[...]
    self.environment = environment
    self.invalid = invalid
  }

  mutating func words() throws -> [String] {
    var values: [String] = []
    while let value = try next() { values.append(value) }
    return values
  }

  mutating func next() throws -> String? {
    input = input.drop(while: \.isWhitespace)
    return input.isEmpty ? nil : try read(split: true)
  }

  mutating func remainder() throws -> String {
    input = input.drop(while: \.isWhitespace)
    return try read()
  }

  private mutating func read(
    split: Bool = false, until end: Character? = nil, depth: Int = 0
  ) throws -> String {
    guard depth < 128 else { throw invalid }
    var value = ""
    while let c = input.popFirst() {
      if c == end || (split && c.isWhitespace) { return value }
      switch c {
      case "'" where end != "\"":
        guard let close = input.firstIndex(of: "'") else { throw invalid }
        value += input[..<close]
        input = input[input.index(after: close)...]
      case "\"":
        value += try read(until: "\"", depth: depth + 1)
      case "\\":
        guard let escaped = input.popFirst() else { throw invalid }
        if end == "\"" && !"\"$\\".contains(escaped) { value.append("\\") }
        value.append(escaped)
      case "$":
        value += try variable(depth: depth)
      default: value.append(c)
      }
    }
    guard end == nil else { throw invalid }
    return value
  }

  private mutating func variable(depth: Int) throws -> String {
    let braced = input.first == "{"
    if braced { input.removeFirst() }
    let name: Substring
    if let first = input.first, "@*#?-$!".contains(first) {
      name = input.prefix(1)
    } else if input.first?.isNumber == true {
      name = input.prefix(while: \.isNumber)
    } else {
      name = input.prefix { $0 == "_" || $0.isLetter || $0.isNumber }
    }
    guard !name.isEmpty else {
      if braced { throw invalid }
      return "$"
    }
    input = input[name.endIndex...]
    let value = environment[String(name)]
    if !braced { return value ?? "" }
    if input.first == "}" {
      input.removeFirst()
      return value ?? ""
    }
    let testEmpty = input.first == ":"
    if testEmpty { input.removeFirst() }
    guard let operation = input.popFirst(), "-+?".contains(operation) else { throw invalid }
    let argument = try read(until: "}", depth: depth + 1)
    let present = value != nil && (!testEmpty || value != "")
    switch operation {
    case "-": return present ? (value ?? "") : argument
    case "+": return present ? argument : ""
    default:
      guard present else { throw invalid }
      return value ?? ""
    }
  }
}
