import Foundation

struct TemplatePrintf {
  private let format: Data
  private let arguments: [TemplateDatum]
  private var cursor: Int
  private var closingBracket: Int
  private var argument = 0
  private var reordered = false

  init(format: Data, arguments: [TemplateDatum]) {
    self.format = format
    self.arguments = arguments
    cursor = format.startIndex
    closingBracket = format.startIndex - 1
  }

  mutating func render() throws -> Data {
    var output = Data()
    while cursor < format.endIndex {
      let end = format[cursor...].firstIndex(of: 37) ?? format.endIndex
      try append(format[cursor..<end], to: &output)
      cursor = end
      if cursor < format.endIndex {
        cursor += 1
        try append(directive(), to: &output)
      }
    }
    if !reordered && argument < arguments.count {
      try append(Data("%!(EXTRA ".utf8), to: &output)
      for (index, datum) in arguments[argument...].enumerated() {
        if index > 0 { try append(Data(", ".utf8), to: &output) }
        try append(badValue(datum), to: &output)
      }
      try append(Data(")".utf8), to: &output)
    }
    return output
  }

  private func append(_ piece: Data, to output: inout Data) throws {
    guard output.count + piece.count <= templateByteLimit else {
      throw templateError("printf output exceeds 4 MiB")
    }
    output.append(piece)
  }

  static func shortestFloat(_ value: Double) -> String {
    var text = String(value)
    if text.hasSuffix(".0") { text.removeLast(2) }
    if !text.contains("e") && abs(value) >= 1_000_000 {
      let negative = text.first == "-"
      let absolute = negative ? text.dropFirst() : text[...]
      let exponent = (absolute.firstIndex(of: ".") ?? absolute.endIndex)
      let power = absolute.distance(from: absolute.startIndex, to: exponent) - 1
      var mantissa = absolute.filter { $0 != "." }
      while mantissa.last == "0" { mantissa.removeLast() }
      if mantissa.count > 1 {
        mantissa.insert(".", at: mantissa.index(after: mantissa.startIndex))
      }
      text = (negative ? "-" : "") + mantissa + "e+" + (power < 10 ? "0" : "") + String(power)
    }
    return text
  }

  static func quoted(_ value: String) -> String {
    let spec = Spec(verb: "q", flags: [], width: 0, precision: nil)
    return String(decoding: spec.quote(Data(value.utf8)), as: UTF8.self)
  }

  private mutating func directive() throws -> Data {
    var flags = Set<Character>()
    while let byte = peek {
      let flag = Character(Unicode.Scalar(byte))
      guard "#0+- ".contains(flag) else { break }
      flags.insert(flag)
      cursor += 1
    }
    var goodIndex = true
    var afterIndex = argumentIndex(valid: &goodIndex)
    var prefix = Data()
    var width: Int
    if peek == 42 {
      cursor += 1
      afterIndex = false
      if case .int(let number) = nextArgument()?.value {
        guard (-100_000...100_000).contains(number) else {
          throw templateError("printf width exceeds 100000")
        }
        if number < 0 { flags.insert("-") }
        width = abs(number)
      } else {
        prefix.append(contentsOf: "%!(BADWIDTH)".utf8)
        width = 0
      }
    } else if let parsed = try digits() {
      if afterIndex { goodIndex = false }
      width = parsed
    } else {
      width = 0
    }
    var precision: Int?
    if peek == 46, cursor + 1 < format.endIndex {
      cursor += 1
      if afterIndex { goodIndex = false }
      afterIndex = argumentIndex(valid: &goodIndex)
      if peek == 42 {
        cursor += 1
        afterIndex = false
        if case .int(let number) = nextArgument()?.value, number >= 0 {
          precision = number
        } else {
          prefix.append(contentsOf: "%!(BADPREC)".utf8)
        }
      } else {
        precision = try digits() ?? 0
      }
    }
    if !afterIndex { _ = argumentIndex(valid: &goodIndex) }
    guard (precision ?? 0) <= 100_000 else {
      throw templateError("printf precision exceeds 100000")
    }
    var runes = format[cursor...].templateRunes
    guard let rune = runes.next() else { return prefix + Data("%!(NOVERB)".utf8) }
    cursor += rune.length
    let verb = Character(rune.scalar ?? "\u{FFFD}")
    if verb == "%" { return prefix + Data("%".utf8) }
    guard goodIndex else { return prefix + Data("%!\(verb)(BADINDEX)".utf8) }
    guard let datum = nextArgument() else {
      return prefix + Data("%!\(verb)(MISSING)".utf8)
    }
    let valueVerb = verb == "v" || verb == "w"
    let spec = Spec(
      verb: verb, flags: valueVerb ? flags.subtracting(["+", "#"]) : flags,
      width: width, precision: precision, sharpValue: valueVerb && flags.contains("#"))
    return prefix + (try spec.format(datum))
  }

  private mutating func argumentIndex(valid: inout Bool) -> Bool {
    guard peek == 91 else { return false }
    reordered = true
    cursor += 1
    if closingBracket < cursor {
      closingBracket = format[cursor...].firstIndex(of: 93) ?? format.endIndex
    }
    let start = cursor
    guard closingBracket < format.endIndex else {
      valid = false
      return false
    }
    cursor = closingBracket + 1
    let digits = format[start..<closingBracket]
    guard !digits.isEmpty else {
      valid = false
      return false
    }
    var number = 0
    for digit in digits {
      guard (48...57).contains(digit), number <= 100_000_000 else {
        valid = false
        return false
      }
      number = number * 10 + Int(digit - 48)
    }
    if arguments.indices.contains(number - 1) {
      argument = number - 1
    } else {
      valid = false
    }
    return true
  }

  private mutating func digits() throws -> Int? {
    let start = cursor
    var value = 0
    while let byte = peek, (48...57).contains(byte) {
      value = value * 10 + Int(byte - 48)
      guard value <= 100_000 else {
        throw templateError("printf width or precision exceeds 100000")
      }
      cursor += 1
    }
    return cursor > start ? value : nil
  }

  private var peek: UInt8? { cursor < format.endIndex ? format[cursor] : nil }

  private mutating func nextArgument() -> TemplateDatum? {
    guard arguments.indices.contains(argument) else { return nil }
    defer { argument += 1 }
    return arguments[argument]
  }

  private struct Spec {
    let verb: Character
    let flags: Set<Character>
    let width: Int
    let precision: Int?
    var sharpValue = false

    func format(_ datum: TemplateDatum) throws -> Data {
      if case .string(let value) = datum.value {
        if verb == "v" {
          return sharpValue ? aligned(quote(limited(value))) : aligned(limited(value))
        }
        if let result = string(value) { return result }
      }
      if case .bytes(let value, _) = datum.value, let result = string(value) { return result }
      if verb == "p", case .fieldsUsed = datum.kind, datum.isNil {
        var pointerFlags = flags
        if pointerFlags.remove("#") == nil { pointerFlags.insert("#") }
        let spec = Spec(verb: "x", flags: pointerFlags, width: width, precision: precision)
        return Data(spec.integer(0, verb: "x").utf8)
      }
      if case .complex(let number) = datum.value, "vbfFeEgGxX".contains(verb) {
        return Data(complex(number).utf8)
      }
      if case .port = datum.kind {
        let display = Data(datum.portDescription.utf8)
        if verb == "v" && !sharpValue { return aligned(limited(display)) }
        if let rendered = string(display) { return rendered }
      }
      if verb != "T" && verb != "p" && verb != "w" {
        if let result = try composite(datum) { return result }
      }
      switch verb {
      case "T":
        let type = Data(datum.typeName.utf8)
        return aligned(datum.typeName == "<nil>" ? type : limited(type))
      case "v":
        if datum.typeName == "<nil>" { return Data(align("<nil>").utf8) }
        if case .int(let number) = datum.value {
          let hex = sharpValue && datum.typeName == "uint8"
          return Data(integer(number, verb: hex ? "x" : "d", prefixed: hex).utf8)
        }
        if case .double(let number) = datum.value {
          return Data(floating(number, verb: "g").utf8)
        }
        return sharpValue ? Data(align(reflected(datum)).utf8) : aligned(datum.bytes)
      default: break
      }
      switch datum.value {
      case .some(.int(let number)):
        if "dboxXO".contains(verb) { return Data(integer(number, verb: verb).utf8) }
        if "cqU".contains(verb) { return Data(rune(number).utf8) }
      case .some(.double(let number)):
        if "fFeEgGxXb".contains(verb) { return Data(floating(number, verb: verb).utf8) }
      case .some(.bool):
        if verb == "t" { return Data(align(datum.description).utf8) }
      default: break
      }
      let fallback = Spec(
        verb: "v", flags: flags, width: width, precision: precision, sharpValue: sharpValue)
      let value =
        datum.typeName == "<nil>"
        ? Data("<nil>".utf8)
        : Data("\(datum.typeName)=".utf8) + (try fallback.format(datum))
      return Data("%!\(verb)(".utf8) + value + Data([41])
    }

    private func complex(_ value: TemplateComplex) -> String {
      let floatVerb = verb == "v" ? "g" : verb
      let imaginary = Spec(
        verb: floatVerb, flags: flags.union(["+"]), width: width, precision: precision)
      return "(" + floating(value.real, verb: floatVerb)
        + imaginary.floating(value.imaginary, verb: floatVerb) + "i)"
    }

    private func composite(_ datum: TemplateDatum) throws -> Data? {
      let sharp = verb == "v" && sharpValue
      let separator = sharp ? Data([44, 32]) : Data([32])
      switch datum.value {
      case .some(.bytes(let bytes, _)):
        let entries = try formatItems(bytes, separator: separator) { try format(.byte($0)) }
        return sharp
          ? Data("[]byte{".utf8) + entries + Data([125]) : Data([91]) + entries + Data([93])
      case .some(.array(let items)):
        let entries = try formatItems(items, separator: separator) { try format(datum.element($0)) }
        return sharp
          ? Data((datum.typeName + "{").utf8) + entries + Data([125])
          : Data([91]) + entries + Data([93])
      case .some(.object(let items)) where datum.isMap:
        if sharp && datum.isNil { return Data((datum.typeName + "(nil)").utf8) }
        let entries = try formatItems(items.keys.sorted(), separator: separator) { key in
          try format(.init(.string(Data(key.utf8)))) + Data([58])
            + format(datum.mapEntry(items[key]))
        }
        return sharp
          ? Data((datum.typeName + "{").utf8) + entries + Data([125])
          : Data("map[".utf8) + entries + Data([93])
      case .some(.object(let fields)) where sharp:
        switch datum.kind {
        case .port:
          let entries = try formatItems(TemplateDatum.portFields, separator: separator) { key in
            try Data((key + ":").utf8) + format(.init(fields[key]))
          }
          return Data((datum.typeName + "{").utf8) + entries + Data([125])
        case .emptyStruct: return Data("struct {}{}".utf8)
        default: return nil
        }
      case .some(.object):
        if case .emptyStruct = datum.kind { return Data([123, 125]) }
        return nil
      default: return nil
      }
    }

    private func formatItems<Items: Sequence>(
      _ items: Items, separator: Data, format: (Items.Element) throws -> Data
    ) throws -> Data {
      var output = Data()
      var bytes = 0
      for (index, item) in items.enumerated() {
        let piece = try format(item)
        bytes += piece.count + (index > 0 ? separator.count : 0)
        guard bytes <= templateByteLimit else { throw templateError("printf output exceeds 4 MiB") }
        if index > 0 { output.append(separator) }
        output.append(piece)
      }
      return output
    }

    private func reflected(_ datum: TemplateDatum) -> String {
      switch datum.value {
      case .some(.int(let value)):
        if case .byte = datum.kind { return "0x" + String(value, radix: 16) }
        return datum.description
      case .some(.string(let value)): return String(decoding: quote(limited(value)), as: UTF8.self)
      case .some(.array(let items)):
        return datum.typeName + "{"
          + items.map { reflected(datum.element($0)) }.joined(separator: ", ") + "}"
      case .some(.object(let fields)):
        return datum.typeName + "{"
          + fields.keys.sorted().map {
            "\(String(decoding: quote(Data($0.utf8)), as: UTF8.self)):\(reflected(.init(fields[$0])))"
          }.joined(separator: ", ") + "}"
      default: return datum.value == nil ? "<nil>" : datum.description
      }
    }

    private func string(_ text: Data) -> Data? {
      switch verb {
      case "s": return aligned(limited(text))
      case "q":
        let text = limited(text)
        if flags.contains("#"),
          text.templateRunes.allSatisfy({ rune in
            guard let scalar = rune.scalar else { return false }
            return scalar != "`" && scalar != "\u{FEFF}" && scalar.value != 127
              && (scalar == "\t" || scalar.value >= 32)
          })
        {
          return aligned(Data([96]) + text + Data([96]))
        }
        return aligned(quote(text))
      case "x", "X":
        let bytes = text.prefix(precision ?? text.count)
        let prefix = flags.contains("#") ? (verb == "X" ? "0X" : "0x") : ""
        let separated = flags.contains(" ")
        let hex = Array((verb == "X" ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
        var result = Data()
        if !separated, !bytes.isEmpty { result.append(contentsOf: prefix.utf8) }
        for (index, byte) in bytes.enumerated() {
          if separated {
            if index > 0 { result.append(32) }
            result.append(contentsOf: prefix.utf8)
          }
          result.append(hex[Int(byte >> 4)])
          result.append(hex[Int(byte & 15)])
        }
        return aligned(result)
      default: return nil
      }
    }

    private func integer(_ value: Int, verb: Character, prefixed: Bool = false) -> String {
      let radix: Int
      switch verb {
      case "b": radix = 2
      case "o", "O": radix = 8
      case "x", "X": radix = 16
      default: radix = 10
      }
      var digits = String(value.magnitude, radix: radix, uppercase: verb == "X")
      if precision == 0 && value == 0 { return align("", zeros: false) }
      let sign = sign(value < 0)
      let digitWidth =
        precision ?? (flags.contains("0") && !flags.contains("-") ? width - sign.count : 0)
      digits = zeros(digitWidth - digits.count) + digits
      var prefix = sign
      if verb == "O" { prefix += "0o" }
      if prefixed || flags.contains("#") {
        switch verb {
        case "b": prefix += "0b"
        case "o", "O":
          if !digits.hasPrefix("0") { prefix += "0" }
        case "x": prefix += "0x"
        case "X": prefix += "0X"
        default: break
        }
      }
      return align(prefix + digits, zeros: false)
    }

    private func rune(_ value: Int) -> String {
      let scalar = UInt32(exactly: value).flatMap(Unicode.Scalar.init)
      let character = String(scalar ?? "\u{FFFD}")
      if verb == "c" { return align(character) }
      if verb == "q" { return aligned(quote(Data(character.utf8), delimiter: 39)).templateText }
      let hex = String(UInt(bitPattern: value), radix: 16, uppercase: true)
      let printable = flags.contains("#") && scalar?.templatePrintable == true
      let body = "U+" + zeros(max(4, precision ?? 0) - hex.count) + hex
      return align(body + (printable ? " '\(character)'" : ""), zeros: false)
    }

    private func floating(_ value: Double, verb: Character) -> String {
      if verb == "b", value.isFinite {
        let bits = value.bitPattern
        let exponent = Int((bits >> 52) & 0x7ff)
        let fraction = bits & 0x000f_ffff_ffff_ffff
        let mantissa = exponent == 0 ? fraction : fraction | (1 << 52)
        let power = max(1, exponent) - 1075
        return alignNumber(
          sign(value.sign == .minus) + String(mantissa) + "p" + (power >= 0 ? "+" : "")
            + String(power))
      }
      if (verb == "g" || verb == "G") && precision == nil && value.isFinite {
        var text = TemplatePrintf.shortestFloat(abs(value))
        if flags.contains("#") {
          let marker = text.firstIndex(of: "e") ?? text.endIndex
          var mantissa = String(text[..<marker])
          let digits = mantissa.filter { $0 != "." }.drop(while: { $0 == "0" }).count
          if !mantissa.contains(".") { mantissa += "." }
          text = mantissa + zeros(6 - max(1, digits)) + text[marker...]
        }
        return alignNumber(sign(value.sign == .minus) + (verb == "G" ? text.uppercased() : text))
      }
      if (verb == "x" || verb == "X") && value.isFinite { return hexadecimal(value, verb: verb) }
      let formatVerb: Character = verb == "b" ? "g" : verb
      let flagString = String("#0-+ ".filter { flags.contains($0) })
      let explicitPrecision = precision.map { ".\($0)" } ?? ""
      let format = "%\(flagString)\(width)\(explicitPrecision)\(formatVerb)"
      let output = String(format: format, value)
      return verb.isLowercase ? output.lowercased() : output.uppercased()
    }

    private func hexadecimal(_ value: Double, verb: Character) -> String {
      let exactDigits = Double.significandBitCount / 4
      let kept = min(precision ?? exactDigits, exactDigits)
      let shift = (exactDigits - kept) * 4
      let significand =
        value == 0 ? 0 : (1 << Double.significandBitCount) | value.significand.significandBitPattern
      var rounded = significand >> shift
      if shift > 0 {
        let remainder = significand - (rounded << shift)
        let halfway = UInt64(1) << (shift - 1)
        if remainder > halfway || (remainder == halfway && rounded & 1 == 1) { rounded += 1 }
      }
      var exponent = value == 0 ? 0 : value.exponent
      if rounded >= (2 << (kept * 4)) {
        rounded >>= 1
        exponent += 1
      }
      let digits = String(rounded, radix: 16)
      var fraction = value == 0 ? zeros(kept) : String(digits.dropFirst())
      if let precision {
        fraction += zeros(precision - kept)
      } else {
        while fraction.last == "0" { fraction.removeLast() }
        if verb == "x" && flags.contains("#") { fraction += zeros(4 - fraction.count) }
      }
      let point = fraction.isEmpty && !flags.contains("#") ? "" : "."
      let text =
        "0x\(digits.first ?? "0")" + point + fraction + "p" + (exponent < 0 ? "-" : "+")
        + (abs(exponent) < 10 ? "0" : "") + String(abs(exponent))
      return alignNumber(sign(value.sign == .minus) + (verb == "X" ? text.uppercased() : text))
    }

    private func sign(_ negative: Bool) -> String {
      if negative { return "-" }
      if flags.contains("+") { return "+" }
      return flags.contains(" ") ? " " : ""
    }

    private func alignNumber(_ text: String) -> String {
      if flags.contains("0"), !flags.contains("-"), let sign = text.first, "+- ".contains(sign) {
        return String(sign) + zeros(width - text.count) + text.dropFirst()
      }
      return align(text)
    }

    private func limited(_ text: Data) -> Data {
      guard let precision else { return text }
      let length = text.templateRunes.prefix(precision).reduce(0) { $0 + $1.length }
      return text.prefix(length)
    }

    func quote(_ text: Data, delimiter: UInt8 = 34) -> Data {
      let escapes: [Unicode.Scalar: String] = [
        "\u{7}": #"\a"#, "\u{8}": #"\b"#, "\t": #"\t"#, "\n": #"\n"#,
        "\u{b}": #"\v"#, "\u{c}": #"\f"#, "\r": #"\r"#, "\\": #"\\"#,
      ]
      var result = Data([delimiter])
      var start = text.startIndex
      for rune in text.templateRunes {
        let end = start + rune.length
        defer { start = end }
        guard let scalar = rune.scalar else {
          result.append(contentsOf: String(format: #"\x%02x"#, text[start]).utf8)
          continue
        }
        if scalar.value == UInt32(delimiter) {
          result.append(92)
          result.append(delimiter)
        } else if let escaped = escapes[scalar] {
          result.append(contentsOf: escaped.utf8)
        } else if scalar.value < 0x20 || scalar.value == 0x7f {
          result.append(contentsOf: String(format: #"\x%02x"#, scalar.value).utf8)
        } else if !scalar.templatePrintable
          || (verb == "q" && flags.contains("+") && !scalar.isASCII)
        {
          let format = scalar.value <= 0xffff ? #"\u%04x"# : #"\U%08x"#
          result.append(contentsOf: String(format: format, scalar.value).utf8)
        } else {
          result.append(text[start..<end])
        }
      }
      result.append(delimiter)
      return result
    }

    private func aligned(_ bytes: Data) -> Data {
      guard width > 0 else { return bytes }
      let padding = max(0, width - bytes.templateRuneCount)
      if flags.contains("-") { return bytes + Data(repeating: 32, count: padding) }
      return Data(repeating: flags.contains("0") ? 48 : 32, count: padding) + bytes
    }

    private func align(_ text: String, zeros useZeros: Bool = true) -> String {
      let padding = max(0, width - text.unicodeScalars.count)
      if flags.contains("-") { return text + String(repeating: " ", count: padding) }
      return String(repeating: useZeros && flags.contains("0") ? "0" : " ", count: padding) + text
    }

    private func zeros(_ count: Int) -> String { String(repeating: "0", count: max(0, count)) }
  }
}

private func badValue(_ datum: TemplateDatum) -> Data {
  if datum.typeName == "<nil>" { return Data("<nil>".utf8) }
  return Data("\(datum.typeName)=".utf8) + datum.bytes
}
