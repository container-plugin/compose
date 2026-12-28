import Foundation

let templateRootVariable = Data("$".utf8)

struct TemplatePipeline {
  struct Binding {
    let names: [Data]
    let assigns: Bool
  }

  let commands: [[TemplateTerm]]
  let binding: Binding?
}

indirect enum TemplateTerm {
  case literal(TemplateValue)
  case number(TemplateNumber)
  case path(variable: Data?, fields: [String])
  case function(TemplateFunction)
  case group(TemplatePipeline, fields: [String])
}

enum TemplateNumber {
  case integer(Int)
  case float(Double, integer: Int?)
  case complex(TemplateComplex)
  case overflowingInteger(String)

  func value(expectingInteger: Bool) throws -> TemplateValue {
    switch self {
    case .integer(let integer): return .int(integer)
    case .float(let float, let integer):
      if expectingInteger, let integer { return .int(integer) }
      return .double(float)
    case .complex(let complex):
      if expectingInteger, complex.imaginary == 0, let integer = Int(exactly: complex.real) {
        return .int(integer)
      }
      return .complex(complex)
    case .overflowingInteger(let text):
      throw templateError(
        expectingInteger ? "expected integer, found \(text)" : "\(text) overflows int")
    }
  }
}

enum TemplateControl: String {
  case `if`, `with`, `range`
}

indirect enum TemplateNode {
  case text(String)
  case emit(TemplatePipeline)
  case control(TemplateControl, TemplatePipeline, body: [TemplateNode], alternative: [TemplateNode])
  case invoke(Data, TemplatePipeline?)
  case flow(TemplateFlow)
}

enum TemplateFlow {
  case next, `break`, `continue`
}

struct TemplateProgram {
  let body: [TemplateNode]
  let definitions: [Data: [TemplateNode]]

  init(_ source: String) throws {
    var parser = TemplateParser(chunks: try TemplateLexer(source).scan())
    var names: Set<Data> = [templateRootVariable]
    let root = try parser.nodes(names: &names, loops: 0, depth: 0).body
    guard parser.atEnd else { throw templateError("unexpected else or end") }
    try parser.define(Data(), body: root)
    definitions = parser.definitions
    body = definitions[Data()] ?? []
  }
}

func templateError(_ message: String) -> ComposeError {
  ComposeError("template parsing error: \(message)")
}

private enum TemplateChunk {
  case text(String)
  case action([TemplateToken])
}

private enum TemplateToken: Equatable {
  case word(String)
  case literal(TemplateValue)
  case suffix(String)
  case leftParen, rightParen, pipe, comma, declare, assign

  var word: String? {
    guard case .word(let name) = self else { return nil }
    return name
  }

  var variable: Data? {
    guard let word, word.hasPrefix("$"),
      word.count == 1 || templateIdentifier(word.dropFirst())
    else { return nil }
    return Data(word.utf8)
  }
}

private func templateIdentifier(_ text: Substring) -> Bool {
  !text.isEmpty
    && text.unicodeScalars.allSatisfy { scalar in
      switch scalar.properties.generalCategory {
      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
        .decimalNumber:
        return true
      default: return scalar == "_"
      }
    }
}

private struct TemplateLexer {
  let bytes: [UInt8]

  init(_ source: String) { bytes = Array(source.utf8) }

  func scan() throws -> [TemplateChunk] {
    var chunks: [TemplateChunk] = []
    var start = 0
    var cursor = 0
    while cursor < bytes.count {
      guard matches(123, 123, at: cursor) else {
        cursor += 1
        continue
      }
      var end = cursor
      cursor += 2
      if bytes.indices.contains(cursor + 1), bytes[cursor] == 45, whitespace(bytes[cursor + 1]) {
        while end > start && whitespace(bytes[end - 1]) { end -= 1 }
        cursor += 2
      }
      if start < end { chunks.append(.text(string(start..<end))) }
      if matches(47, 42, at: cursor) {
        cursor += 2
        while cursor < bytes.count && !matches(42, 47, at: cursor) { cursor += 1 }
        guard cursor < bytes.count else { throw templateError("unclosed comment") }
        cursor += 2
        let trims = closingTrim(at: cursor)
        if trims { cursor += 2 }
        guard matches(125, 125, at: cursor) else {
          throw templateError("expected '}}' after comment")
        }
        cursor += 2
        if trims {
          while cursor < bytes.count && whitespace(bytes[cursor]) { cursor += 1 }
        }
      } else {
        chunks.append(.action(try action(at: &cursor)))
      }
      start = cursor
    }
    if start < bytes.count { chunks.append(.text(string(start..<bytes.count))) }
    return chunks
  }

  private func action(at cursor: inout Int) throws -> [TemplateToken] {
    var tokens: [TemplateToken] = []
    var previousEnd = -1
    while cursor < bytes.count {
      let trims = closingTrim(at: cursor)
      if trims || matches(125, 125, at: cursor) {
        cursor += trims ? 4 : 2
        if trims {
          while cursor < bytes.count && whitespace(bytes[cursor]) { cursor += 1 }
        }
        return tokens
      }
      let start = cursor
      switch bytes[cursor] {
      case let byte where whitespace(byte):
        cursor += 1
        continue
      case 34, 39, 96:
        tokens.append(.literal(try quoted(at: &cursor)))
      case 40: tokens.append(.leftParen)
      case 41: tokens.append(.rightParen)
      case 44: tokens.append(.comma)
      case 61: tokens.append(.assign)
      case 124: tokens.append(.pipe)
      case 58 where matches(58, 61, at: cursor):
        cursor += 1
        tokens.append(.declare)
      default:
        while cursor < bytes.count && !whitespace(bytes[cursor])
          && ![34, 39, 40, 41, 44, 58, 61, 96, 124, 125].contains(bytes[cursor])
        {
          cursor += 1
        }
        guard cursor > start else {
          throw templateError("unexpected character '\(string(start..<(start + 1)))'")
        }
        let word = string(start..<cursor)
        tokens.append(
          word.hasPrefix(".") && previousEnd == start && tokens.last == .rightParen
            ? .suffix(word) : .word(word))
      }
      if cursor == start || tokens.last == .declare { cursor += 1 }
      if previousEnd == start, tokens.count > 1 {
        let previous = tokens[tokens.count - 2]
        switch (previous, tokens[tokens.count - 1]) {
        case (.word, .word), (.word, .literal), (.literal, .word), (.literal, .literal),
          (.rightParen, .word), (.rightParen, .literal), (.suffix, .literal),
          (.word, .leftParen), (.literal, .leftParen), (.rightParen, .leftParen),
          (.suffix, .leftParen):
          throw templateError("expected a delimiter between operands")
        default: break
        }
      }
      previousEnd = cursor
    }
    throw templateError("unclosed action")
  }

  private func quoted(at cursor: inout Int) throws -> TemplateValue {
    let quote = bytes[cursor]
    cursor += 1
    var text: [UInt8] = []
    while cursor < bytes.count {
      let byte = bytes[cursor]
      cursor += 1
      if byte == quote {
        if quote != 39 { return .string(Data(text)) }
        if text.count == 1, let value = text.first { return .int(Int(value)) }
        if let result = String(bytes: text, encoding: .utf8),
          result.unicodeScalars.count == 1, let scalar = result.unicodeScalars.first
        {
          return .int(Int(scalar.value))
        }
        throw templateError("invalid character constant")
      }
      if quote == 96 {
        if byte != 13 { text.append(byte) }
      } else if byte == 92 {
        text += try escape(quote: quote, at: &cursor)
      } else if byte == 10 {
        throw templateError("newline in quoted string")
      } else {
        text.append(byte)
      }
    }
    throw templateError("unclosed quoted string")
  }

  private func escape(quote: UInt8, at cursor: inout Int) throws -> [UInt8] {
    guard cursor < bytes.count else { throw templateError("unfinished escape sequence") }
    let byte = bytes[cursor]
    cursor += 1
    switch byte {
    case quote, 92: return [byte]
    case 97: return [7]
    case 98: return [8]
    case 102: return [12]
    case 110: return [10]
    case 114: return [13]
    case 116: return [9]
    case 118: return [11]
    case 120, 117, 85, 48...55:
      let octal = (48...55).contains(byte)
      if octal { cursor -= 1 }
      let size = octal ? 3 : (byte == 120 ? 2 : (byte == 117 ? 4 : 8))
      let end = cursor + size
      guard end <= bytes.count,
        bytes[cursor..<end].allSatisfy({
          octal
            ? (48...55).contains($0)
            : (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }),
        let number = UInt32(string(cursor..<end), radix: octal ? 8 : 16)
      else { throw templateError("invalid numeric escape sequence") }
      cursor = end
      if octal || byte == 120 {
        guard let value = UInt8(exactly: number) else {
          throw templateError("escape sequence is outside a byte")
        }
        return [value]
      }
      guard let scalar = Unicode.Scalar(number) else {
        throw templateError("invalid Unicode escape sequence")
      }
      return Array(String(scalar).utf8)
    default: throw templateError("invalid escape sequence")
    }
  }

  private func string(_ range: Range<Int>) -> String {
    String(decoding: bytes[range], as: UTF8.self)
  }

  private func matches(_ a: UInt8, _ b: UInt8, at index: Int) -> Bool {
    bytes.indices.contains(index + 1) && bytes[index] == a && bytes[index + 1] == b
  }

  private func closingTrim(at index: Int) -> Bool {
    bytes.indices.contains(index + 1) && whitespace(bytes[index]) && bytes[index + 1] == 45
      && matches(125, 125, at: index + 2)
  }

  private func whitespace(_ byte: UInt8) -> Bool { [9, 10, 13, 32].contains(byte) }
}

private struct TemplateParser {
  let chunks: [TemplateChunk]
  private var cursor = 0
  var definitions: [Data: [TemplateNode]] = [:]

  init(chunks: [TemplateChunk]) { self.chunks = chunks }

  var atEnd: Bool { cursor == chunks.count }

  mutating func nodes(names: inout Set<Data>, loops: Int, depth: Int) throws -> (
    body: [TemplateNode], stop: [TemplateToken]?
  ) {
    guard depth <= 128 else { throw templateError("too many nested actions") }
    var body: [TemplateNode] = []
    while !atEnd {
      switch chunks[cursor] {
      case .text(let text):
        cursor += 1
        body.append(.text(text))
      case .action(let tokens):
        let word = tokens.first?.word
        if word == "else" || word == "end" { return (body, tokens) }
        cursor += 1
        if let word, let control = TemplateControl(rawValue: word) {
          body.append(
            try self.control(
              control, tokens: tokens.dropFirst(), names: names, loops: loops,
              depth: depth))
        } else if word == "break" || word == "continue" {
          guard loops > 0, tokens.count == 1 else {
            throw templateError("unexpected '\(word ?? "")' outside a range or with arguments")
          }
          body.append(.flow(word == "break" ? .break : .continue))
        } else if word == "define" || word == "block" || word == "template" {
          if let invocation = try named(tokens, names: &names, depth: depth) {
            body.append(invocation)
          }
        } else {
          var expression = TemplateExpressionParser(tokens: tokens[...], names: names)
          body.append(.emit(try expression.parse()))
          names = expression.names
        }
      }
    }
    return (body, nil)
  }

  private mutating func control(
    _ kind: TemplateControl, tokens: ArraySlice<TemplateToken>, names: Set<Data>, loops: Int,
    depth: Int
  ) throws -> TemplateNode {
    var expression = TemplateExpressionParser(tokens: tokens, names: names)
    let pipeline = try expression.parse(maxBindings: kind == .range ? 2 : 1)
    var branchNames = expression.names
    let (body, stop) = try nodes(
      names: &branchNames, loops: loops + (kind == .range ? 1 : 0), depth: depth + 1)
    guard let stop else { throw templateError("missing {{end}} for \(kind.rawValue)") }
    cursor += 1
    if stop == [.word("end")] {
      return .control(kind, pipeline, body: body, alternative: [])
    }
    guard stop.first == .word("else") else { throw templateError("unexpected tokens after end") }
    let alternative: [TemplateNode]
    if stop.count == 1 {
      var alternativeNames = branchNames
      let (nodes, terminator) = try self.nodes(
        names: &alternativeNames, loops: loops, depth: depth + 1)
      guard terminator == [.word("end")] else {
        throw templateError("missing {{end}} after else")
      }
      cursor += 1
      alternative = nodes
    } else if kind != .range && stop[1] == .word(kind.rawValue) {
      alternative = [
        try control(
          kind, tokens: stop.dropFirst(2), names: branchNames, loops: loops,
          depth: depth + 1)
      ]
    } else {
      throw templateError("unexpected tokens after else")
    }
    return .control(kind, pipeline, body: body, alternative: alternative)
  }

  private mutating func named(
    _ tokens: [TemplateToken], names: inout Set<Data>, depth: Int
  ) throws -> TemplateNode? {
    guard tokens.count > 1, case .literal(.string(let name)) = tokens[1] else {
      throw templateError("expected a quoted template name")
    }
    let kind = tokens[0].word
    let arguments = tokens.dropFirst(2)
    let pipeline: TemplatePipeline?
    if kind == "define" {
      guard depth == 0, arguments.isEmpty else { throw templateError("unexpected define") }
      pipeline = nil
    } else if kind == "template" && arguments.isEmpty {
      pipeline = nil
    } else {
      var expression = TemplateExpressionParser(tokens: arguments, names: names)
      pipeline = try expression.parse()
      names = expression.names
    }
    if kind != "template" {
      var localNames: Set<Data> = [templateRootVariable]
      let (body, end) = try nodes(names: &localNames, loops: 0, depth: depth + 1)
      guard end == [.word("end")] else {
        throw templateError("missing {{end}} for '\(name.templateText)'")
      }
      cursor += 1
      try define(name, body: body)
    }
    return kind == "define" ? nil : .invoke(name, pipeline)
  }

  mutating func define(_ name: Data, body: [TemplateNode]) throws {
    func hasContent(_ nodes: [TemplateNode]) -> Bool {
      nodes.contains { node in
        guard case .text(let text) = node else { return true }
        return text.unicodeScalars.contains { !$0.properties.isWhitespace }
      }
    }
    if let previous = definitions[name], hasContent(previous) {
      if hasContent(body) {
        throw templateError("multiple definitions of template '\(name.templateText)'")
      }
      return
    }
    definitions[name] = body
  }
}

private struct TemplateExpressionParser {
  var tokens: ArraySlice<TemplateToken>
  var names: Set<Data>

  mutating func parse(maxBindings: Int = 1) throws -> TemplatePipeline {
    let pipeline = try pipeline(maxBindings: maxBindings, depth: 0)
    guard tokens.isEmpty else { throw templateError("unexpected token in action") }
    return pipeline
  }

  private mutating func pipeline(maxBindings: Int, depth: Int) throws -> TemplatePipeline {
    guard depth <= 128 else { throw templateError("too many nested expressions") }
    let binding = try binding(maxBindings: maxBindings)
    var commands: [[TemplateTerm]] = []
    repeat {
      var command: [TemplateTerm] = []
      while let token = tokens.first, token != .pipe, token != .rightParen {
        command.append(try term(depth: depth))
      }
      guard !command.isEmpty else {
        if tokens.first == .pipe { throw templateError(#"unexpected "|" in command"#) }
        throw templateError("missing command in pipeline")
      }
      if !commands.isEmpty {
        let executable: Bool
        switch command[0] {
        case .literal, .number: executable = false
        case .path(nil, let fields): executable = !fields.isEmpty
        default: executable = true
        }
        guard executable else {
          throw templateError("non-executable command in pipeline stage \(commands.count + 1)")
        }
      }
      commands.append(command)
      if tokens.first != .pipe { break }
      tokens = tokens.dropFirst()
      if tokens.isEmpty || tokens.first == .rightParen { break }
    } while true
    return TemplatePipeline(commands: commands, binding: binding)
  }

  private mutating func binding(maxBindings: Int) throws -> TemplatePipeline.Binding? {
    guard let first = tokens.first?.variable else { return nil }
    var tail = tokens.dropFirst()
    var variables = [first]
    while tail.first == .comma {
      tail = tail.dropFirst()
      guard let variable = tail.first?.variable else {
        throw templateError("expected another variable after ','")
      }
      variables.append(variable)
      tail = tail.dropFirst()
    }
    guard let operatorToken = tail.first, [.declare, .assign].contains(operatorToken) else {
      return nil
    }
    guard variables.count <= maxBindings else {
      throw templateError("too many variable declarations")
    }
    let assigns = operatorToken == .assign
    names.formUnion(variables)
    tokens = tail.dropFirst()
    return .init(names: variables, assigns: assigns)
  }

  private mutating func term(depth: Int) throws -> TemplateTerm {
    guard let token = tokens.popFirst() else { throw templateError("missing expression") }
    switch token {
    case .literal(let value): return .literal(value)
    case .leftParen:
      let pipeline = try pipeline(maxBindings: 1, depth: depth + 1)
      guard tokens.popFirst() == .rightParen else { throw templateError("unclosed parenthesis") }
      if case .suffix(let suffix) = tokens.first {
        tokens = tokens.dropFirst()
        return .group(pipeline, fields: try fields(suffix.dropFirst()))
      }
      return .group(pipeline, fields: [])
    case .word("."): return .path(variable: nil, fields: [])
    case .word("true"): return .literal(.bool(true))
    case .word("false"): return .literal(.bool(false))
    case .word("nil"): return .literal(.null)
    case .word(let word):
      if let number = try number(word) { return .number(number) }
      if word.hasPrefix(".") { return .path(variable: nil, fields: try fields(word.dropFirst())) }
      if word.hasPrefix("$") {
        let components = word.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let name = Data(components[0].utf8)
        guard names.contains(name) else {
          throw templateError("undefined variable '\(components[0])'")
        }
        return .path(variable: name, fields: components.count == 2 ? try fields(components[1]) : [])
      }
      if let function = TemplateFunction(rawValue: word) { return .function(function) }
      throw templateError("function '\(word)' is not defined")
    default: throw templateError("unexpected token in expression")
    }
  }

  private func fields(_ path: Substring) throws -> [String] {
    let fields = path.split(separator: ".", omittingEmptySubsequences: false)
    guard !fields.isEmpty, fields.allSatisfy(templateIdentifier) else {
      throw templateError("invalid field path '.\(path)'")
    }
    return fields.map(String.init)
  }

  private func number(_ word: String) throws -> TemplateNumber? {
    let signed = word.hasPrefix("-") || word.hasPrefix("+")
    let unsigned = signed ? word.dropFirst() : word[...]
    guard
      signed || isDecimalDigit(unsigned.utf8.first)
        || (unsigned.hasPrefix(".") && isDecimalDigit(unsigned.utf8.dropFirst().first))
    else { return nil }
    if word.hasSuffix("i"), let value = complexNumber(word.dropLast()) { return .complex(value) }

    let radix: Int
    let numeral: Substring
    let prefixed: Bool
    switch unsigned.prefix(2).lowercased() {
    case "0x": (radix, numeral, prefixed) = (16, unsigned.dropFirst(2), true)
    case "0o": (radix, numeral, prefixed) = (8, unsigned.dropFirst(2), true)
    case "0b": (radix, numeral, prefixed) = (2, unsigned.dropFirst(2), true)
    default:
      (radix, numeral, prefixed) = (unsigned.hasPrefix("0") ? 8 : 10, unsigned, false)
    }
    if let digits = integerDigits(numeral, prefixed: prefixed) {
      if let integer = Int((word.hasPrefix("-") ? "-" : "") + digits, radix: radix) {
        // Go's untyped constants classify signed hex containing e/E as floats.
        if signed && radix == 16 && (digits.contains("e") || digits.contains("E")) {
          return .float(Double(integer), integer: integer)
        }
        return .integer(integer)
      }
      if !signed && UInt64(digits, radix: radix) != nil { return .overflowingInteger(word) }
    }
    if let float = floatingPoint(word[...]) {
      guard word.contains(where: { ".eEpP".contains($0) }) else {
        throw templateError("integer overflow: '\(word)'")
      }
      return .float(float, integer: Int(exactly: float))
    }
    throw templateError("illegal number syntax: '\(word)'")
  }

  private func isDecimalDigit(_ byte: UInt8?) -> Bool {
    byte.map { (48...57).contains($0) } ?? false
  }

  private func integerDigits(_ numeral: Substring, prefixed: Bool) -> String? {
    var previousWasDigit = prefixed
    for character in numeral {
      if character.isHexDigit {
        previousWasDigit = true
      } else if character == "_" && previousWasDigit {
        previousWasDigit = false
      } else {
        return nil
      }
    }
    guard previousWasDigit else { return nil }
    return numeral.replacingOccurrences(of: "_", with: "")
  }

  private func complexNumber(_ word: Substring) -> TemplateComplex? {
    let unsigned = word.first == "-" || word.first == "+" ? word.dropFirst() : word
    let exponent: Set<Character> =
      unsigned.lowercased().hasPrefix("0x") ? ["p", "P"] : ["e", "E"]
    let separator = word.indices.dropFirst().first { index in
      "+-".contains(word[index]) && !exponent.contains(word[word.index(before: index)])
    }
    if let separator {
      guard let real = floatingPoint(word[..<separator]),
        let imaginary = floatingPoint(word[separator...])
      else { return nil }
      return .init(real: real, imaginary: imaginary)
    }
    guard let imaginary = floatingPoint(word) else { return nil }
    return .init(real: 0, imaginary: imaginary)
  }

  private func floatingPoint(_ text: Substring) -> Double? {
    let decimal =
      /(?<number>[+-]?(?:[0-9](?:_?[0-9])*(?:\.(?:[0-9](?:_?[0-9])*)?)?|\.[0-9](?:_?[0-9])*)(?:[eE][+-]?[0-9](?:_?[0-9])*)?)/
    let hexadecimal =
      /(?<number>[+-]?0[xX](?:_?[0-9a-fA-F](?:_?[0-9a-fA-F])*(?:\.(?:[0-9a-fA-F](?:_?[0-9a-fA-F])*)?)?|\.[0-9a-fA-F](?:_?[0-9a-fA-F])*)[pP][+-]?[0-9](?:_?[0-9])*)/
    guard
      let number = text.wholeMatch(of: decimal)?.number
        ?? text.wholeMatch(of: hexadecimal)?.number,
      let value = Double(number.replacingOccurrences(of: "_", with: "")), value.isFinite
    else { return nil }
    return value
  }

}
