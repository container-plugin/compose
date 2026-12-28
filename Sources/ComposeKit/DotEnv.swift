import Foundation

enum DotEnv {
  static func load(_ url: URL, environment: [String: String], raw: Bool = false) throws -> [String:
    String]
  {
    try load(
      url, environment: environment, format: raw ? "raw" : "", required: true, kind: "env file")
  }

  static func load(
    _ url: URL,
    environment: [String: String],
    previous: [String: String] = [:],
    format: String = "",
    required: Bool = true,
    kind: String,
    recordInput: (URL) -> Void = { _ in }
  ) throws -> [String: String] {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch is CocoaError where url.resolvingSymlinksInPath().path == "/dev/null" {
      data = Data()
    } catch {
      let failure = error as NSError
      let missing =
        (failure.domain == NSCocoaErrorDomain
          && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(
            failure.code))
        || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
      if missing {
        if !required { return [:] }
        throw ComposeError("\(kind) \(url.path) not found")
      }
      throw ComposeError("cannot read \(kind) \(url.path): \(failure.localizedDescription)")
    }
    recordInput(url)
    guard let contents = String(validating: data, as: UTF8.self) else {
      throw ComposeError("\(kind) \(url.path) must contain valid UTF-8")
    }
    var parser = Parser(contents)
    do {
      switch format {
      case "", ".env":
        return try parser.read(environment: environment, previous: previous)
      case "raw":
        return try parser.readRaw(environment: environment)
      default:
        throw ComposeError("unsupported env_file format \"\(format)\"")
      }
    } catch {
      throw ComposeError("\(kind) \(url.path): \(error)")
    }
  }

  private struct Parser {
    private let text: String.UnicodeScalarView
    private var cursor: String.Index
    private var line = 1

    init(_ contents: String) {
      text = contents.unicodeScalars
      cursor = text.startIndex
    }

    private var next: Unicode.Scalar? {
      cursor == text.endIndex ? nil : text[cursor]
    }

    private mutating func advance() {
      if next == "\n" { line += 1 }
      text.formIndex(after: &cursor)
    }

    private static func isSeparatorSpace(_ scalar: Unicode.Scalar) -> Bool {
      " \t\u{0B}\u{0C}\r\u{85}\u{A0}".unicodeScalars.contains(scalar)
    }

    private mutating func skipSeparatorSpace() {
      while let next, Self.isSeparatorSpace(next) { advance() }
    }

    private mutating func readLine() -> String {
      let start = cursor
      while let next, next != "\n" { advance() }
      let result = String(text[start..<cursor])
      if next == "\n" { advance() }
      return result
    }

    mutating func readRaw(environment: [String: String]) throws -> [String: String] {
      var entries: [String: String] = [:]
      while next != nil {
        let currentLine = line
        let rawLine = readLine()
        // Docker's raw reader bounds each line before stripping the BOM, CR and indentation.
        guard rawLine.utf8.count < 64 * 1024 else {
          throw ComposeError("line \(currentLine): raw env file line exceeds 65535 bytes")
        }
        var scalars = rawLine.unicodeScalars[...]
        if currentLine == 1, scalars.first == "\u{FEFF}" { scalars = scalars.dropFirst() }
        if scalars.last == "\r" { scalars = scalars.dropLast() }
        let content = String(scalars.drop(while: { $0.properties.isWhitespace }))
        if content.isEmpty || content.hasPrefix("#") { continue }
        let pair = content.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = String(pair[0])
        guard !key.isEmpty, !key.contains(" "), !key.contains("\t") else {
          throw ComposeError("line \(currentLine): expected a variable name without whitespace")
        }
        if pair.count == 2 {
          entries[key] = String(pair[1])
        } else if let value = environment[exactName: key] {
          entries[key] = value
        }
      }
      return entries
    }

    mutating func read(
      environment: [String: String], previous: [String: String]
    ) throws -> [String: String] {
      var entries: [String: String] = [:]
      if next == "\u{FEFF}" { advance() }
      while next != nil {
        while let next, next.properties.isWhitespace { advance() }
        if next == "#" {
          _ = readLine()
          continue
        }
        guard next != nil else { break }
        let currentLine = line
        do {
          let name = try readName()
          guard next == "=" || next == ":" else {
            if let value = environment[exactName: name] { entries[name] = value }
            if next == "\n" { advance() }
            continue
          }
          advance()
          skipSeparatorSpace()
          var interpolation = Interpolation(lookup: {
            environment[exactName: $0] ?? entries[exactName: $0] ?? previous[exactName: $0]
          })
          entries[name] = try readValue(interpolation: &interpolation)
        } catch {
          throw ComposeError("line \(currentLine): \(error)")
        }
      }
      return entries
    }

    private mutating func readName() throws -> String {
      if text[cursor...].starts(with: "export".unicodeScalars) {
        let end = text.index(cursor, offsetBy: 6)
        if end < text.endIndex, " \t\n\r\u{0C}".unicodeScalars.contains(text[end]) {
          cursor = end
          skipSeparatorSpace()
        }
      }
      let start = cursor
      var end = start
      while let next {
        if Self.isSeparatorSpace(next) {
          advance()
        } else if Self.isNameCharacter(next) {
          advance()
          end = cursor
        } else {
          break
        }
      }
      guard end > start else { throw ComposeError("expected a variable name") }
      let name = String(text[start..<end])
      guard !name.contains(" ") else { throw ComposeError("variable name contains a space") }
      if let next, next != "=", next != ":", next != "\n" {
        throw ComposeError("unexpected character '\(next)' after variable name \(name)")
      }
      return name
    }

    private mutating func readValue(interpolation: inout Interpolation) throws -> String {
      guard let quote = next, quote == "'" || quote == "\"" else {
        let line = readLine()
        let value = line[..<(line.range(of: " #")?.lowerBound ?? line.endIndex)].unicodeScalars
        guard let last = value.lastIndex(where: { !$0.properties.isWhitespace }) else { return "" }
        return try interpolation.expandString(String(value[...last]))
      }

      advance()
      var value = ""
      while let character = next {
        advance()
        if character == quote {
          return quote == "'" ? value : try interpolation.expandString(value)
        }
        if character == "\\", let escaped = next {
          if escaped == quote {
            value.unicodeScalars.append(escaped)
            advance()
            continue
          }
          if quote == "\"", let replacement = Self.escapes[escaped] {
            value.append(replacement)
            advance()
            continue
          }
          if quote == "\"", escaped == "0" {
            value.append(readOctalEscape())
            continue
          }
          value.unicodeScalars.append(character)
          value.unicodeScalars.append(escaped)
          advance()
          continue
        }
        value.unicodeScalars.append(character)
      }
      throw ComposeError("unterminated quoted value")
    }

    private static let escapes: [Unicode.Scalar: String] = [
      "a": "\u{07}", "b": "\u{08}", "f": "\u{0C}", "n": "\n", "r": "\r", "t": "\t",
      "v": "\u{0B}", "\\": "\\", "$": "$$",
    ]

    private mutating func readOctalEscape() -> String {
      advance()
      let start = cursor
      var count = 0
      while count < 3, let next, ("0"..."9").contains(next) {
        advance()
        count += 1
      }
      let digits = String(text[start..<cursor])
      if count == 3, let number = UInt8(digits, radix: 8) {
        return String(Unicode.Scalar(number))
      }
      return "\\" + digits
    }

    private static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
      if "_-.[]".unicodeScalars.contains(scalar) { return true }
      switch scalar.properties.generalCategory {
      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
        .decimalNumber, .letterNumber, .otherNumber:
        return true
      default:
        return false
      }
    }
  }
}
