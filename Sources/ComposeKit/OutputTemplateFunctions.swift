import Foundation

enum TemplateFunction: String {
  case json, split, join, title, lower, upper, pad, truncate
  case and, call, html, index, slice, js, len, not, or, print, printf, println, urlquery
  case eq, ne, lt, le, gt, ge

  func expectsInteger(at index: Int) -> Bool {
    switch self {
    case .pad: return index == 1 || index == 2
    case .truncate: return index == 1
    default: return false
    }
  }

  func apply(_ arguments: [TemplateDatum], headers: Bool) throws -> TemplateDatum {
    switch self {
    case .json, .title, .lower, .upper, .len, .not: try require(arguments, count: 1...1)
    case .split, .join, .truncate, .ne, .lt, .le, .gt, .ge:
      try require(arguments, count: 2...2)
    case .pad: try require(arguments, count: 3...3)
    case .slice: try require(arguments, count: 1...4)
    case .and, .call, .index, .or, .printf: try require(arguments, minimum: 1)
    case .eq: try require(arguments, minimum: 2)
    case .html, .js, .print, .println, .urlquery: break
    }

    if headers {
      switch self {
      case .split, .join:
        _ = try string(arguments[1])
        return .init(.string(try string(arguments[0])))
      case .truncate:
        _ = try integer(arguments[1])
        return .init(.string(try string(arguments[0])))
      case .json, .title, .lower, .upper:
        return .init(.string(try string(arguments[0])))
      default: break
      }
    }

    switch self {
    case .json:
      let json = try arguments[0].json()
      return .init(.string(Data(json.utf8)))
    case .split:
      let input = try string(arguments[0])
      let separator = try string(arguments[1])
      return .init(.array(try split(input, separator: separator)))
    case .join:
      let separator = try string(arguments[1])
      switch arguments[0].value {
      case .some(.bytes(let bytes, _)):
        return try join(bytes.lazy.map { Data(String($0).utf8) }, separator: separator)
      case .some(.array(let elements)):
        return try join(elements.lazy.map { arguments[0].element($0).bytes }, separator: separator)
      case .some(.object(let entries)) where arguments[0].isMap:
        let values = entries.values.map { arguments[0].mapEntry($0).bytes }.sorted {
          $0.lexicographicallyPrecedes($1)
        }
        return try join(values, separator: separator)
      case nil, .null: return .init(.string(Data()))
      default: throw templateError("join expects a slice or map, got \(arguments[0].typeName)")
      }
    case .title, .lower, .upper:
      return .init(.string(cased(try string(arguments[0]))))
    case .pad:
      let input = try string(arguments[0])
      let left = try integer(arguments[1])
      let right = try integer(arguments[2])
      if input.isEmpty { return .init(.string(input)) }
      guard (0...100_000).contains(left), (0...100_000).contains(right) else {
        throw templateError("pad counts must be between 0 and 100000")
      }
      return .init(
        .string(Data(repeating: 32, count: left) + input + Data(repeating: 32, count: right)))
    case .truncate:
      let input = try string(arguments[0])
      let length = try integer(arguments[1])
      guard length >= 0 else { throw templateError("truncate length cannot be negative") }
      return .init(.string(input.prefix(length)))
    case .and, .or: return arguments[arguments.count - 1]
    case .not: return .init(.bool(!arguments[0].truth))
    case .len:
      let count: Int
      switch arguments[0].value {
      case .some(.string(let value)), .some(.bytes(let value, _)): count = value.count
      case .some(.array(let value)): count = value.count
      case .some(.object(let value)) where arguments[0].isMap: count = value.count
      default: throw templateError("len cannot be applied to \(arguments[0].typeName)")
      }
      return .init(.int(count))
    case .index:
      var result = arguments[0]
      guard result.value != nil && result.value != .null else {
        throw templateError("index of nil")
      }
      for item in arguments.dropFirst() {
        result = try index(result, item)
      }
      return result
    case .slice: return try slice(arguments)
    case .call: throw templateError("call expects a function value")
    case .print, .println:
      return .init(.string(printValues(arguments, line: self == .println)))
    case .printf:
      let format = try string(arguments[0])
      var formatter = TemplatePrintf(format: format, arguments: Array(arguments.dropFirst()))
      return .init(.string(try formatter.render()))
    case .html:
      return .init(.string(escapeHTML(printValues(arguments))))
    case .js:
      return .init(.string(escapeJS(printValues(arguments))))
    case .urlquery:
      return .init(.string(escapeQuery(printValues(arguments))))
    case .eq, .ne, .lt, .le, .gt, .ge:
      return .init(.bool(try compare(arguments)))
    }
  }

  private func require(
    _ arguments: [TemplateDatum], count: ClosedRange<Int>
  ) throws {
    guard count.contains(arguments.count) else {
      let expected =
        count.lowerBound == count.upperBound
        ? String(count.lowerBound) : "\(count.lowerBound) to \(count.upperBound)"
      throw templateError("\(rawValue) expects \(expected) arguments, got \(arguments.count)")
    }
  }

  private func require(_ arguments: [TemplateDatum], minimum: Int) throws {
    guard arguments.count >= minimum else {
      throw templateError(
        "\(rawValue) expects at least \(minimum) arguments, got \(arguments.count)")
    }
  }

  private func string(_ datum: TemplateDatum) throws -> Data {
    guard case .some(.string(let text)) = datum.value else {
      throw templateError("\(rawValue) expects a string, got \(datum.typeName)")
    }
    return text
  }

  private func integer(_ datum: TemplateDatum, acceptsByte: Bool = false) throws -> Int {
    if !acceptsByte, case .byte = datum.kind {
      throw templateError("\(rawValue) expects an int, got uint8")
    }
    guard case .some(.int(let number)) = datum.value else {
      throw templateError("\(rawValue) expects an integer, got \(datum.typeName)")
    }
    return number
  }

  private func cased(_ bytes: Data) -> Data {
    let input = bytes.templateText
    var output = String.UnicodeScalarView()
    var atBoundary = true
    for scalar in input.unicodeScalars {
      let mapped: Unicode.Scalar
      switch self {
      case .lower: mapped = scalar.properties.lowercaseMapping.unicodeScalars.first ?? scalar
      case .upper:
        mapped =
          singleScalar(scalar.properties.uppercaseMapping)
          ?? singleScalar(scalar.properties.titlecaseMapping) ?? scalar
      default:
        mapped = atBoundary ? singleScalar(scalar.properties.titlecaseMapping) ?? scalar : scalar
        atBoundary =
          scalar.isASCII
          ? !CharacterSet.alphanumerics.contains(scalar) && scalar.value != 95
          : scalar.properties.isWhitespace
      }
      output.append(mapped)
    }
    return Data(String(output).utf8)
  }

  private func singleScalar(_ text: String) -> Unicode.Scalar? {
    let scalars = text.unicodeScalars
    return scalars.count == 1 ? scalars.first : nil
  }

  private func split(_ input: Data, separator: Data) throws -> [TemplateValue] {
    let limit = 100_000
    var elements: [TemplateValue] = []
    if separator.isEmpty {
      var from = input.startIndex
      for rune in input.templateRunes {
        guard elements.count < limit else { throw templateError("split exceeds 100000 elements") }
        let end = from + rune.length
        elements.append(.string(input[from..<end]))
        from = end
      }
    } else {
      var start = input.startIndex
      while let delimiter = input.range(of: separator, in: start..<input.endIndex) {
        guard elements.count < limit - 1 else {
          throw templateError("split exceeds 100000 elements")
        }
        elements.append(.string(input[start..<delimiter.lowerBound]))
        start = delimiter.upperBound
      }
      elements.append(.string(input[start...]))
    }
    return elements
  }

  private func join(_ values: some Sequence<Data>, separator: Data) throws -> TemplateDatum {
    var result = Data()
    for (index, value) in values.enumerated() {
      let separatorLength = index > 0 ? separator.count : 0
      guard result.count + separatorLength + value.count <= templateByteLimit else {
        throw templateError("join result exceeds 4 MiB")
      }
      if index > 0 { result.append(separator) }
      result.append(value)
    }
    return .init(.string(result))
  }

  private func index(_ base: TemplateDatum, _ item: TemplateDatum) throws -> TemplateDatum {
    switch base.value {
    case .some(.object(let values)) where base.isMap:
      guard let key = String(data: try string(item), encoding: .utf8) else { return .missing }
      return base.mapEntry(values[key])
    case .some(.array(let values)):
      let offset = try integer(item, acceptsByte: true)
      guard values.indices.contains(offset) else {
        throw templateError("index out of range: \(offset)")
      }
      return base.element(values[offset])
    case .some(.string(let value)), .some(.bytes(let value, _)):
      let offset = try integer(item, acceptsByte: true)
      guard offset >= 0, offset < value.count else {
        throw templateError("index out of range: \(offset)")
      }
      let position = value.startIndex + offset
      return .byte(value[position])
    default: throw templateError("index cannot be applied to \(base.typeName)")
    }
  }

  private func slice(_ arguments: [TemplateDatum]) throws -> TemplateDatum {
    let datum = arguments[0]
    let length: Int
    let capacity: Int
    switch datum.value {
    case .some(.array(let value)):
      length = value.count
      capacity = datum.sliceBacking?.count ?? length
    case .some(.bytes(let value, let backing)):
      length = value.count
      capacity = backing?.count ?? length
    case .some(.string(let value)):
      guard arguments.count < 4 else {
        throw templateError("slice of a string accepts two indices")
      }
      length = value.count
      capacity = length
    default: throw templateError("slice cannot be applied to \(datum.typeName)")
    }
    let indices = try arguments.dropFirst().map { try integer($0, acceptsByte: true) }
    let start = indices.first ?? 0
    let end = indices.count >= 2 ? indices[1] : length
    let limit = indices.count == 3 ? indices[2] : capacity
    guard start >= 0, start <= end, end <= limit, limit <= capacity else {
      throw templateError("slice index out of range")
    }
    switch datum.value {
    case .some(.array(let value)):
      let backing = datum.sliceBacking ?? value[...]
      let base = backing.startIndex
      return .init(
        .array(Array(backing[(base + start)..<(base + end)])), kind: datum.kind,
        sliceBacking: backing[(base + start)..<(base + limit)])
    case .some(.bytes(let value, let backing)):
      let tail = (backing ?? value).dropFirst(start)
      return .init(.bytes(tail.prefix(end - start), backing: tail.prefix(limit - start)))
    case .some(.string(let value)):
      return .init(.string(value.dropFirst(start).prefix(end - start)))
    default: preconditionFailure("slice operand already checked")
    }
  }

  private func compare(_ arguments: [TemplateDatum]) throws -> Bool {
    if self == .eq || self == .ne {
      let left = arguments[0]
      for right in arguments.dropFirst() {
        if try equal(left, right) { return self == .eq }
      }
      return self == .ne
    }
    let ordered: ComparisonResult
    switch (arguments[0].value, arguments[1].value) {
    case (.some(.int(let left)), .some(.int(let right))): ordered = order(left, right)
    case (.some(.double(let left)), .some(.double(let right))): ordered = order(left, right)
    case (.some(.string(let left)), .some(.string(let right))):
      ordered =
        left == right
        ? .orderedSame
        : (left.lexicographicallyPrecedes(right) ? .orderedAscending : .orderedDescending)
    default: throw templateError("incompatible types for \(rawValue)")
    }
    switch self {
    case .lt: return ordered == .orderedAscending
    case .le: return ordered != .orderedDescending
    case .gt: return ordered == .orderedDescending
    default: return ordered != .orderedAscending
    }
  }

  private func equal(_ left: TemplateDatum, _ right: TemplateDatum) throws -> Bool {
    switch (left.value ?? .null, right.value ?? .null) {
    case (.null, _), (_, .null): return left.isNil && right.isNil
    case (.bool(let left), .bool(let right)): return left == right
    case (.int(let left), .int(let right)): return left == right
    case (.double(let left), .double(let right)): return left == right
    case (.complex(let left), .complex(let right)): return left == right
    case (.string(let left), .string(let right)): return left == right
    case (.object(let fields), .object(let other)):
      switch (left.kind, right.kind) {
      case (.port, .port): return fields == other
      case (.row, .row), (.emptyStruct, .emptyStruct): return true
      case (.port, .emptyStruct), (.emptyStruct, .port): return false
      default:
        if left.isMap && right.isMap {
          if left.isNil || right.isNil { return left.isNil && right.isNil }
          throw templateError("cannot compare map values")
        }
        throw templateError("incompatible types for \(rawValue)")
      }
    case (.array, .array), (.bytes, .bytes): throw templateError("cannot compare slice values")
    default: throw templateError("incompatible types for \(rawValue)")
    }
  }

  private func order<T: Comparable>(_ left: T, _ right: T) -> ComparisonResult {
    if left == right { return .orderedSame }
    return left < right ? .orderedAscending : .orderedDescending
  }
}

private func printValues(_ arguments: [TemplateDatum], line: Bool = false) -> Data {
  var result = Data()
  var previousWasString = true
  for (index, argument) in arguments.enumerated() {
    let isString: Bool
    if case .some(.string) = argument.value { isString = true } else { isString = false }
    if index > 0 && (line || (!isString && !previousWasString)) { result.append(32) }
    result.append(argument.value == nil ? Data("<nil>".utf8) : argument.bytes)
    previousWasString = isString
  }
  if line { result.append(10) }
  return result
}

private func escapeHTML(_ text: Data) -> Data {
  let replacements: [UInt8: String] = [
    38: "&amp;", 39: "&#39;", 34: "&#34;", 60: "&lt;", 62: "&gt;", 0: "\u{FFFD}",
  ]
  var result = Data()
  for byte in text {
    if let replacement = replacements[byte] {
      result.append(contentsOf: replacement.utf8)
    } else {
      result.append(byte)
    }
  }
  return result
}

private func escapeJS(_ text: Data) -> Data {
  let replacements: [Unicode.Scalar: String] = [
    "\\": "\\\\", "'": "\\'", "\"": "\\\"", "<": "\\u003C", ">": "\\u003E",
    "&": "\\u0026", "=": "\\u003D",
  ]
  var result = Data()
  var start = text.startIndex
  for rune in text.templateRunes {
    let end = start + rune.length
    if let scalar = rune.scalar {
      if let replacement = replacements[scalar] {
        result.append(contentsOf: replacement.utf8)
      } else if !scalar.templatePrintable && scalar.value != 127 {
        result.append(contentsOf: String(format: "\\u%04X", scalar.value).utf8)
      } else {
        result.append(text[start..<end])
      }
    } else {
      result.append(text[start..<end])
    }
    start = end
  }
  return result
}

private func escapeQuery(_ text: Data) -> Data {
  var result = Data()
  for byte in text {
    switch byte {
    case 45, 46, 48...57, 65...90, 95, 97...122, 126: result.append(byte)
    case 32: result.append(43)
    default: result.append(contentsOf: String(format: "%%%02X", byte).utf8)
    }
  }
  return result
}
