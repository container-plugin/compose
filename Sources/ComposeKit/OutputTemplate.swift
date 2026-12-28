import Foundation
import ICU

let templateByteLimit = 4_194_304

extension TemplateProgram {
  func logTag(_ fields: [String: String]) throws -> String {
    let value = TemplateValue.object(fields.mapValues { .string(Data($0.utf8)) })
    var evaluation = TemplateEvaluation(
      root: .init(value, kind: .row(.log, nil)), definitions: definitions)
    try evaluation.render(body)
    return String(decoding: evaluation.output, as: UTF8.self)
  }
}

struct OutputTemplate {
  private static let outputLimit = 64 * 1024 * 1024
  enum Context: String {
    case container = "*formatter.ContainerContext"
    case volume = "*formatter.volumeContext"
    case stats = "*container.statsContext"
    case log = "*logger.Info"
  }

  private let table: Bool
  private let program: TemplateProgram

  init(_ format: String) throws {
    table = format.hasPrefix("table")
    let source = (table ? String(format.dropFirst("table".count)) : format)
      .trimmingCharacters(in: .init(charactersIn: " "))
      .replacingOccurrences(of: #"\t"#, with: "\t")
      .replacingOccurrences(of: #"\n"#, with: "\n")
    program = try TemplateProgram(source)
  }

  func write(
    _ rows: [Value], columns: [(String, String)], headers: [String: String],
    context: Context, labels: [String: [String: String]]?,
    write: (Data) -> Void = FileHandle.standardOutput.write
  ) throws {
    var bytes = 0
    let lines = try rows.map { row in
      let rowLabels = labels.map { $0[row["Name"].string ?? "", default: [:]] }
      var evaluation = TemplateEvaluation(
        root: .init(TemplateValue(row), kind: .row(context, rowLabels)),
        definitions: program.definitions)
      try evaluation.render(program.body)
      bytes += evaluation.output.count + 1
      guard bytes <= Self.outputLimit else {
        throw templateError("template output exceeds 64 MiB")
      }
      return evaluation.output
    }
    if table {
      let headings = headers.merging(Dictionary(uniqueKeysWithValues: columns)) { _, column in
        column
      }
      var evaluation = TemplateEvaluation(
        root: .init(.object(headings.mapValues { .string(Data($0.utf8)) }), kind: .header),
        definitions: program.definitions, headers: true)
      try? evaluation.render(program.body)
      try Self.writeTable([evaluation.output] + lines, write: write)
    } else {
      for var line in lines {
        line.append(10)
        write(line)
      }
    }
  }

  private struct TableLine {
    let cells: [(bytes: Data, width: Int)]
    let sectionBreak: Bool
    let terminated: Bool
  }

  static func writeTable(
    _ lines: [Data], minimumWidth: Int = 10, write: (Data) -> Void = FileHandle.standardOutput.write
  ) throws {
    write(try formatTable(lines, minimumWidth: minimumWidth))
  }

  private static func formatTable(_ lines: [Data], minimumWidth: Int) throws -> Data {
    var input = Data()
    for line in lines {
      input.append(line)
      input.append(10)
    }
    var table: [TableLine] = []
    var remainingCells = 1_000_000
    var cells: [(bytes: Data, width: Int)] = []
    var start = input.startIndex
    var escaped = false
    for (index, marker) in input.enumerated() {
      if marker == 0xff { escaped.toggle() }
      guard !escaped, (9...12).contains(marker) else { continue }
      remainingCells -= 1
      guard remainingCells >= 0 else { throw templateError("table exceeds 1000000 cells") }
      let cell = input[start..<index]
      let width = marker == 9 || marker == 11 ? Self.tableWidth(cell) : 0
      cells.append((cell, width))
      start = index + 1
      if marker == 10 || marker == 12 {
        table.append(.init(cells: cells, sectionBreak: marker == 12, terminated: true))
        cells = []
      }
    }
    if start < input.endIndex {
      guard remainingCells > 0 else { throw templateError("table exceeds 1000000 cells") }
      cells.append((input[start...], 0))
      table.append(.init(cells: cells, sectionBreak: false, terminated: false))
    }
    var output = Data()
    var bytes = 0
    var widths: [Int] = []
    for (line, row) in table.enumerated() {
      let columns = row.cells.count - 1
      if widths.count > columns { widths.removeLast(widths.count - columns) }
      for (column, cell) in row.cells.enumerated() {
        var padding = 0
        if column < columns {
          if column == widths.count {
            var width = minimumWidth
            for candidate in table[line...] {
              guard candidate.cells.count > column + 1 else { break }
              width = max(width, candidate.cells[column].width + 3)
              if candidate.sectionBreak { break }
            }
            widths.append(width)
          }
          padding = widths[column] - cell.width
        }
        bytes += cell.bytes.count + padding + (column == columns && row.terminated ? 1 : 0)
        guard bytes <= Self.outputLimit else {
          throw templateError("template output exceeds 64 MiB")
        }
        output.append(cell.bytes)
        if padding > 0 { output.append(Data(repeating: 32, count: padding)) }
      }
      if row.terminated { output.append(10) }
      if row.sectionBreak { widths.removeAll(keepingCapacity: true) }
    }
    return output
  }

  private static func tableWidth(_ cell: Data) -> Int {
    var width = 0
    var start = cell.startIndex
    for index in cell.indices where cell[index] == 0xff {
      width += segmentWidth(cell[start..<index])
      start = index + 1
    }
    return width + segmentWidth(cell[start...])
  }

  private static func segmentWidth(_ segment: Data) -> Int {
    if segment.allSatisfy({ $0 < 128 }) {
      return segment.reduce(0) { $0 + ((32...126).contains($1) ? 1 : 0) }
    }
    return segment.templateText.reduce(into: 0) { width, character in
      var glyphWidth: Int?
      for scalar in character.unicodeScalars {
        let value = Int32(scalar.value)
        if glyphWidth == nil && value >= 0x1100
          && (u_hasBinaryProperty(value, UCHAR_EMOJI) != 0
            || (0x1100...0x11ff).contains(value)
            || (0xa960...0xa97f).contains(value) || (0xac00...0xd7ff).contains(value))
        {
          glyphWidth = 0
        }
        let scalarWidth = tableScalarWidth(scalar)
        if let glyph = glyphWidth {
          glyphWidth = min(2, glyph + scalarWidth)
        } else {
          width += scalarWidth
        }
      }
      width += glyphWidth ?? 0
    }
  }

  private static func tableScalarWidth(_ scalar: Unicode.Scalar) -> Int {
    switch scalar.value {
    case 0...0x1f, 0x7f...0x9f, 0xad, 0x61c, 0x70f, 0x180b...0x180e, 0x200b...0x200f,
      0x2028...0x202e, 0x2060...0x2064, 0x2066...0x206f, 0xfeff, 0xfff9...0xfffb,
      0xfffe...0xffff, 0x13430...0x1343f, 0x1bca0...0x1bca3, 0x1d173...0x1d17a, 0xe0001:
      return 0
    default:
      let category = scalar.properties.generalCategory
      if category == .nonspacingMark || category == .enclosingMark { return 0 }
      return isWide(scalar) ? 2 : 1
    }
  }

  static func isWide(_ scalar: Unicode.Scalar) -> Bool {
    let width = u_getIntPropertyValue(Int32(scalar.value), UCHAR_EAST_ASIAN_WIDTH)
    return width == U_EA_WIDE.rawValue || width == U_EA_FULLWIDTH.rawValue
  }
}

struct TemplateComplex: Equatable {
  let real: Double
  let imaginary: Double

  var description: String {
    let sign = imaginary.sign == .minus ? "" : "+"
    return
      "(\(TemplatePrintf.shortestFloat(real))\(sign)\(TemplatePrintf.shortestFloat(imaginary))i)"
  }
}

indirect enum TemplateValue: Equatable {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  case complex(TemplateComplex)
  case string(Data)
  case bytes(Data, backing: Data? = nil)
  case array([TemplateValue])
  case object([String: TemplateValue])
  case directive

  init(_ value: Value) {
    switch value {
    case .null: self = .null
    case .bool(let value): self = .bool(value)
    case .int(let value): self = .int(value)
    case .double(let value): self = .double(value)
    case .string(let value): self = .string(Data(value.utf8))
    case .array(let items): self = .array(items.map(TemplateValue.init))
    case .object(let items): self = .object(items.mapValues(TemplateValue.init))
    case .reset, .overrideValue: self = .directive
    }
  }

  func jsonValue() throws -> Value {
    switch self {
    case .null: return .null
    case .bool(let value): return .bool(value)
    case .int(let value): return .int(value)
    case .double(let value): return .double(value)
    case .string(let value):
      return .string(value.templateText)
    case .bytes(let bytes, _): return .string(bytes.base64EncodedString())
    case .array(let items): return .array(try items.map { try $0.jsonValue() })
    case .object(let items): return .object(try items.mapValues { try $0.jsonValue() })
    case .complex: throw templateError("json: unsupported type: complex128")
    case .directive: throw ComposeError("unresolved Compose merge directive")
    }
  }
}

struct TemplateRunes: Sequence, IteratorProtocol {
  private var parser = Unicode.UTF8.ForwardParser()
  private var input: Data.Iterator
  private var invalidRemaining = 0

  init(_ bytes: Data) { input = bytes.makeIterator() }

  mutating func next() -> (scalar: Unicode.Scalar?, length: Int)? {
    if invalidRemaining > 0 {
      invalidRemaining -= 1
      return (nil, 1)
    }
    switch parser.parseScalar(from: &input) {
    case .valid(let encoded): return (Unicode.UTF8.decode(encoded), encoded.count)
    case .error(let length):
      // Go consumes one byte for each invalid rune.
      invalidRemaining = length - 1
      return (nil, 1)
    case .emptyInput: return nil
    }
  }
}

extension Data {
  var templateRunes: TemplateRunes { TemplateRunes(self) }

  var templateText: String {
    if let decoded = String(data: self, encoding: .utf8) { return decoded }
    var decoded = String.UnicodeScalarView()
    for rune in templateRunes { decoded.append(rune.scalar ?? "\u{FFFD}") }
    return String(decoded)
  }

  var templateRuneCount: Int {
    templateRunes.reduce(0) { count, _ in count + 1 }
  }
}

extension Unicode.Scalar {
  var templatePrintable: Bool {
    if value == 32 { return true }
    switch properties.generalCategory {
    case .control, .format, .surrogate, .privateUse, .unassigned, .spaceSeparator,
      .lineSeparator, .paragraphSeparator:
      return false
    default: return true
    }
  }
}

struct TemplateDatum {
  final class FieldsUsed {
    static let size: TemplateValue = .object(["Size": .object([:])])
    var includesSize = false
  }

  enum Kind {
    case data
    case byte
    case nilInterface
    case row(OutputTemplate.Context, [String: String]?)
    case header
    case fieldsUsed(FieldsUsed)
    case emptyStruct
    case ports
    case port
  }

  private let storedValue: TemplateValue?
  let kind: Kind
  let sliceBacking: ArraySlice<TemplateValue>?

  init(_ value: TemplateValue?, kind: Kind = .data, sliceBacking: ArraySlice<TemplateValue>? = nil)
  {
    storedValue = value
    self.kind = kind
    self.sliceBacking = sliceBacking
  }

  var value: TemplateValue? {
    if case .fieldsUsed(let fields) = kind {
      return fields.includesSize ? FieldsUsed.size : .object([:])
    }
    return storedValue
  }

  func charge(to budget: inout Int) throws {
    if case .fieldsUsed = kind {
      try Self.charge(FieldsUsed.size, to: &budget)
    } else {
      try Self.charge(value, to: &budget)
    }
  }

  private static func charge(_ value: TemplateValue?, to budget: inout Int) throws {
    budget -= 1
    switch value {
    case .some(.string(let text)), .some(.bytes(let text, _)): budget -= text.count
    case .some(.array(let elements)):
      for element in elements { try charge(element, to: &budget) }
    case .some(.object(let fields)):
      for (key, element) in fields {
        budget -= key.utf8.count
        try charge(element, to: &budget)
      }
    default: break
    }
    guard budget >= 0 else { throw templateError("template exceeded data limit") }
  }

  static var missing: TemplateDatum { TemplateDatum(nil) }

  var isMap: Bool {
    switch kind {
    case .data, .header, .fieldsUsed: true
    default: false
    }
  }

  var isNil: Bool {
    if case .fieldsUsed(let fields) = kind { return !fields.includesSize }
    return value == nil || value == .null
  }

  var truth: Bool {
    switch value {
    case nil, .null: return false
    case .some(.bool(let value)): return value
    case .some(.int(let value)): return value != 0
    case .some(.double(let value)): return value != 0
    case .some(.string(let value)), .some(.bytes(let value, _)): return !value.isEmpty
    case .some(.array(let value)): return !value.isEmpty
    case .some(.object(let value)):
      if isMap { return !value.isEmpty }
      return true
    case .some(.complex(let value)): return value.real != 0 || value.imaginary != 0
    case .some(.directive): return true
    }
  }

  var bytes: Data {
    switch value {
    case .some(.string(let text)): return text
    case .some(.bytes(let bytes, _)):
      var result = Data([91])
      for (index, byte) in bytes.enumerated() {
        if index > 0 { result.append(32) }
        result.append(contentsOf: String(byte).utf8)
      }
      result.append(93)
      return result
    case .some(.array(let values)):
      var result = Data("[".utf8)
      for (index, value) in values.enumerated() {
        if index > 0 { result.append(32) }
        result.append(element(value).bytes)
      }
      result.append(93)
      return result
    case .some(.object(let fields)):
      if case .port = kind { return Data(portDescription.utf8) }
      if case .emptyStruct = kind { return Data("{}".utf8) }
      var result = Data("map[".utf8)
      for (index, key) in fields.keys.sorted().enumerated() {
        if index > 0 { result.append(32) }
        result.append(contentsOf: key.utf8)
        result.append(58)
        result.append(mapEntry(fields[key]).bytes)
      }
      result.append(93)
      return result
    default: return Data(description.utf8)
    }
  }

  var description: String {
    switch value {
    case nil: return "<no value>"
    case .null: return "<nil>"
    case .some(.double(let number)): return TemplatePrintf.shortestFloat(number)
    case .some(.complex(let number)): return number.description
    case .some(.int(let number)): return String(number)
    case .some(.bool(let value)): return String(value)
    case .some(.string), .some(.bytes), .some(.array), .some(.object):
      return String(decoding: bytes, as: UTF8.self)
    case .some(.directive): return "<no value>"
    }
  }

  var typeName: String {
    if case .row(let context, _) = kind { return context.rawValue }
    switch value {
    case nil, .null: return "<nil>"
    case .some(.string): return "string"
    case .some(.bytes): return "[]uint8"
    case .some(.int):
      if case .byte = kind { return "uint8" }
      return "int"
    case .some(.double): return "float64"
    case .some(.complex): return "complex128"
    case .some(.bool): return "bool"
    case .some(.array(let elements)):
      if case .ports = kind { return "api.PortPublishers" }
      if elements.allSatisfy({ if case .string = $0 { true } else { false } }) {
        return "[]string"
      }
      return "[]interface {}"
    case .some(.object):
      if case .port = kind { return "api.PortPublisher" }
      if case .header = kind { return "formatter.SubHeaderContext" }
      if case .emptyStruct = kind { return "struct {}" }
      return "map[string]interface {}"
    default: return "interface {}"
    }
  }

  func mapEntry(_ value: TemplateValue?) -> Self {
    if case .fieldsUsed = kind, value != nil { return .init(value, kind: .emptyStruct) }
    return .init(value)
  }

  static let portFields = ["URL", "TargetPort", "PublishedPort", "Protocol"]

  func json() throws -> String {
    if case .fieldsUsed = kind, isNil { return "null" }
    let result: String
    switch (kind, value) {
    case (.port, .some(.object(let fields))):
      let pairs = try Self.portFields.map { key in
        try Self(fields[key]).jsonPair(key)
      }
      result = "{" + pairs.joined(separator: ",") + "}"
    case (.ports, .some(.array(let elements))):
      result = "[" + (try elements.map { try element($0).json() }).joined(separator: ",") + "]"
    case (.row, .some(.object(let fields))):
      let pairs = try fields.keys.sorted().map { key in
        try Self(fields[key], kind: key == "Publishers" ? .ports : .data).jsonPair(key)
      }
      result = ("{" + pairs.joined(separator: ",") + "}")
        .replacingOccurrences(of: "&", with: #"\u0026"#)
        .replacingOccurrences(of: "<", with: #"\u003c"#)
        .replacingOccurrences(of: ">", with: #"\u003e"#)
    case (_, .some(.double(let number))):
      return try Self.jsonNumber(number)
    default:
      result = try (value ?? .null).jsonValue().json()
    }
    return
      result
      .replacingOccurrences(of: "\u{2028}", with: #"\u2028"#)
      .replacingOccurrences(of: "\u{2029}", with: #"\u2029"#)
  }

  private func jsonPair(_ key: String) throws -> String {
    try Value.string(key).json() + ":" + json()
  }

  private static func jsonNumber(_ value: Double) throws -> String {
    guard value.isFinite else { throw templateError("json: unsupported value: \(value)") }
    let text = TemplatePrintf.shortestFloat(value)
    guard let marker = text.firstIndex(of: "e"),
      let exponent = Int(text[text.index(after: marker)...])
    else { return text }
    var mantissa = text[..<marker]
    if mantissa.hasSuffix(".0") { mantissa = mantissa.dropLast(2) }
    if exponent < -6 || exponent >= 21 {
      return "\(mantissa)e\(exponent >= 0 ? "+" : "")\(exponent)"
    }
    let sign = mantissa.hasPrefix("-") ? "-" : ""
    let digits = mantissa.dropFirst(sign.count).filter { $0 != "." }
    let point = exponent + 1
    if point <= 0 { return sign + "0." + String(repeating: "0", count: -point) + digits }
    if point >= digits.count {
      return sign + digits + String(repeating: "0", count: point - digits.count)
    }
    return sign + digits.prefix(point) + "." + digits.dropFirst(point)
  }

  var hostPort: String {
    let address = portField("URL")
    let ip = address.contains(":") ? "[\(address)]" : address
    return "\(ip):\(portField("PublishedPort"))"
  }

  var portDescription: String {
    "\(portField("TargetPort"))/\(portField("Protocol")) -> \(hostPort)"
  }

  private func portField(_ name: String) -> String {
    guard case .object(let fields) = value, let field = fields[name] else { return "" }
    return Self(field).description
  }

  static func byte(_ value: UInt8) -> Self {
    .init(.int(Int(value)), kind: .byte)
  }

  func element(_ value: TemplateValue) -> TemplateDatum {
    if case .ports = kind { return Self(value, kind: .port) }
    return Self(value)
  }
}

private struct TemplateEvaluation {
  let definitions: [Data: [TemplateNode]]
  let headers: Bool
  var output = Data()
  private var steps = 0
  private var outputBytes = 0
  private var remainingData = 8 * templateByteLimit
  private let fieldsUsed = TemplateDatum.FieldsUsed()
  private var variables: [(name: Data, value: TemplateDatum)]

  init(root: TemplateDatum, definitions: [Data: [TemplateNode]], headers: Bool = false) {
    self.definitions = definitions
    self.headers = headers
    variables = [(templateRootVariable, root)]
  }

  mutating func render(_ nodes: [TemplateNode]) throws {
    _ = try walk(nodes, dot: variables[0].value, depth: 0)
  }

  private mutating func walk(_ nodes: [TemplateNode], dot: TemplateDatum, depth: Int) throws
    -> TemplateFlow
  {
    guard depth <= 128 else { throw templateError("template exceeded execution depth") }
    for node in nodes {
      try tick()
      let flow: TemplateFlow
      switch node {
      case .text(let text): try append(Data(text.utf8))
      case .emit(let pipeline):
        let value = try evaluate(pipeline, dot: dot)
        if pipeline.binding == nil {
          try value.charge(to: &remainingData)
          try append(value.bytes)
        }
      case .control(let kind, let pipeline, let body, let alternative):
        flow = try control(kind, pipeline, body, alternative, dot: dot, depth: depth + 1)
        if flow != .next { return flow }
      case .invoke(let name, let pipeline):
        guard let nodes = definitions[name] else {
          throw templateError("template '\(String(decoding: name, as: UTF8.self))' is not defined")
        }
        let argument = try pipeline.map { try evaluate($0, dot: dot) } ?? .missing
        let callerVariables = variables
        variables = [(templateRootVariable, argument)]
        defer { variables = callerVariables }
        _ = try walk(nodes, dot: argument, depth: depth + 1)
      case .flow(let flow): return flow
      }
    }
    return .next
  }

  private mutating func control(
    _ kind: TemplateControl, _ pipeline: TemplatePipeline, _ body: [TemplateNode],
    _ alternative: [TemplateNode], dot: TemplateDatum, depth: Int
  ) throws -> TemplateFlow {
    let mark = variables.count
    defer { variables.removeLast(variables.count - mark) }
    let value = try evaluate(pipeline, dot: dot)
    if kind == .range {
      if try loop(value, binding: pipeline.binding, body: body, depth: depth) { return .next }
      let flow = try walk(alternative, dot: dot, depth: depth)
      return flow == .break ? .next : flow
    }
    let branchDot = value.truth && kind == .with ? value : dot
    return try walk(value.truth ? body : alternative, dot: branchDot, depth: depth)
  }

  private mutating func loop(
    _ value: TemplateDatum, binding: TemplatePipeline.Binding?, body: [TemplateNode], depth: Int
  ) throws -> Bool {
    switch value.value {
    case .some(.bytes(let bytes, _)):
      for (index, byte) in bytes.enumerated() {
        if try iteration(.init(.int(index)), .byte(byte), binding, body, depth) == .break {
          break
        }
      }
      return !bytes.isEmpty
    case .some(.array(let elements)):
      for (index, element) in elements.enumerated() {
        if try iteration(.init(.int(index)), value.element(element), binding, body, depth) == .break
        {
          break
        }
      }
      return !elements.isEmpty
    case .some(.object(let entries)):
      guard value.isMap else {
        throw templateError("range cannot iterate over \(value.typeName)")
      }
      for key in entries.keys.sorted() {
        if try iteration(
          .init(.string(Data(key.utf8))), value.mapEntry(entries[key]), binding, body, depth)
          == .break
        {
          break
        }
      }
      return !entries.isEmpty
    case .some(.int(let count)):
      guard (binding?.names.count ?? 0) <= 1 else {
        throw templateError("range over an integer accepts at most one variable")
      }
      for element in 0..<max(0, count) {
        let item = TemplateDatum(.int(element), kind: value.kind)
        if try iteration(.missing, item, binding, body, depth) == .break {
          break
        }
      }
      return count > 0
    case nil, .null: return false
    default: throw templateError("range cannot iterate over \(value.typeName)")
    }
  }

  private mutating func iteration(
    _ key: TemplateDatum, _ value: TemplateDatum, _ binding: TemplatePipeline.Binding?,
    _ body: [TemplateNode], _ depth: Int
  ) throws -> TemplateFlow {
    try tick()
    if let binding {
      let contents = binding.names.count == 2 ? [key, value] : [value]
      if binding.assigns {
        try bind(binding, values: contents)
      } else {
        for (offset, datum) in contents.enumerated() {
          variables[variables.count - contents.count + offset].value = datum
        }
      }
    }
    let mark = variables.count
    defer { variables.removeLast(variables.count - mark) }
    return try walk(body, dot: value, depth: depth)
  }

  private mutating func evaluate(_ pipeline: TemplatePipeline, dot: TemplateDatum) throws
    -> TemplateDatum
  {
    var result: TemplateDatum?
    for command in pipeline.commands {
      if case .literal(.null) = command[0] { throw templateError("nil is not a command") }
      result = try evaluate(command[0], arguments: command.dropFirst(), piped: result, dot: dot)
    }
    let value: TemplateDatum
    if let result, case .nilInterface = result.kind {
      value = .missing
    } else {
      value = result ?? .missing
    }
    if let binding = pipeline.binding {
      try bind(binding, values: Array(repeating: value, count: binding.names.count))
    }
    return value
  }

  private mutating func evaluate(
    _ term: TemplateTerm, arguments: ArraySlice<TemplateTerm> = [], piped: TemplateDatum? = nil,
    dot: TemplateDatum, expectingInteger: Bool = false
  ) throws -> TemplateDatum {
    try tick()
    if case .function(let function) = term {
      var values: [TemplateDatum] = []
      var bytes = templateByteLimit
      for (index, argument) in arguments.enumerated() {
        let value = try evaluate(
          argument, dot: dot, expectingInteger: function.expectsInteger(at: index)
        )
        if (function == .and && !value.truth) || (function == .or && value.truth) { return value }
        try value.charge(to: &bytes)
        values.append(value)
      }
      if let piped {
        try piped.charge(to: &bytes)
        values.append(piped)
      }
      remainingData -= templateByteLimit - bytes
      guard remainingData >= 0 else { throw templateError("template exceeded data limit") }
      let result = try function.apply(values, headers: headers)
      if function == .json, case .some(.row(.container, _)) = values.first?.kind {
        fieldsUsed.includesSize = true
      }
      var resultBudget = min(templateByteLimit, remainingData)
      let initialResultBudget = resultBudget
      try result.charge(to: &resultBudget)
      remainingData -= initialResultBudget - resultBudget
      return result
    }
    let start: TemplateDatum
    let fields: [String]
    switch term {
    case .path(let name, let path):
      start =
        try name.map { name in
          guard let binding = variables.last(where: { $0.name == name }) else {
            throw templateError("undefined variable '\(name.templateText)'")
          }
          return binding.value
        } ?? dot
      fields = path
    case .group(let pipeline, let path):
      start = try evaluate(pipeline, dot: dot)
      fields = path
    case .literal(let value):
      start = .init(value)
      fields = []
    case .number(let number):
      start = .init(try number.value(expectingInteger: expectingInteger))
      fields = []
    case .function: preconditionFailure("function already evaluated")
    }
    var value = start
    var supplied: [TemplateDatum] = []
    for expression in arguments { supplied.append(try evaluate(expression, dot: dot)) }
    if let piped { supplied.append(piped) }
    guard let last = fields.last else {
      guard supplied.isEmpty else { throw templateError("cannot give arguments to this value") }
      return value
    }
    for field in fields.dropLast() { value = try member(value, field: field) }
    return try member(value, field: last, arguments: supplied)
  }

  private mutating func member(
    _ datum: TemplateDatum, field: String, arguments: [TemplateDatum] = []
  ) throws -> TemplateDatum {
    if field == "Label" {
      switch datum.kind {
      case .row(_, let labels?):
        let name = try labelName(arguments)
        guard let key = String(data: name, encoding: .utf8),
          let index = labels.index(forKey: key),
          labels[index].key.utf8.elementsEqual(name)
        else { return .init(.string(Data())) }
        return .init(.string(Data(labels[index].value.utf8)))
      case .header:
        let name = try labelName(arguments)
        let start = name.lastIndex(of: 46).map { $0 + 1 } ?? name.startIndex
        return .init(.string(Data(name[start...].map { $0 == 45 || $0 == 95 ? 32 : $0 })))
      default: break
      }
    }
    guard arguments.isEmpty else {
      throw templateError("field '.\(field)' does not accept arguments")
    }
    if case .row(let context, _) = datum.kind {
      if context != .log, field == "MarshalJSON" {
        let json = try datum.json()
        guard json.utf8.count <= templateByteLimit else {
          throw templateError("MarshalJSON output exceeds 4 MiB")
        }
        let bytes = TemplateDatum(.bytes(Data(json.utf8)))
        try bytes.charge(to: &remainingData)
        if context == .container { fieldsUsed.includesSize = true }
        return bytes
      }
      if context != .log, field == "Header" || field == "FullHeader" {
        return .init(.null, kind: .nilInterface)
      }
      if context == .container {
        if field == "Size" { fieldsUsed.includesSize = true }
        if field == "FieldsUsed" {
          return .init(nil, kind: .fieldsUsed(fieldsUsed))
        }
      }
    }
    if case .port = datum.kind {
      switch field {
      case "HostPort": return .init(.string(Data(datum.hostPort.utf8)))
      case "String": return .init(.string(Data(datum.portDescription.utf8)))
      default: break
      }
    }
    guard case .some(.object(let fields)) = datum.value else {
      if datum.value == nil { return .missing }
      if case .nilInterface = datum.kind {
        throw templateError("nil pointer evaluating interface {}.\(field)")
      }
      throw templateError("can't evaluate field \(field) in type \(datum.typeName)")
    }
    switch datum.kind {
    case .data, .byte, .nilInterface, .header, .fieldsUsed: return datum.mapEntry(fields[field])
    case .row, .port, .ports, .emptyStruct:
      guard let value = fields[field] else {
        throw templateError("can't evaluate field \(field) in type \(datum.typeName)")
      }
      return .init(value, kind: field == "Publishers" ? .ports : .data)
    }
  }

  private func labelName(_ arguments: [TemplateDatum]) throws -> Data {
    guard arguments.count == 1, case .string(let name) = arguments[0].value else {
      throw templateError(".Label expects one string argument")
    }
    return name
  }

  private mutating func bind(_ binding: TemplatePipeline.Binding, values: [TemplateDatum]) throws {
    for (name, value) in zip(binding.names, values) {
      if binding.assigns {
        guard let index = variables.lastIndex(where: { $0.name == name }) else {
          throw templateError("undefined variable '\(name.templateText)'")
        }
        variables[index].value = value
      } else {
        variables.append((name, value))
      }
    }
  }

  private mutating func tick() throws {
    steps += 1
    guard steps <= 100_000 else { throw templateError("template exceeded execution limit") }
  }

  private mutating func append(_ text: Data) throws {
    outputBytes += text.count
    guard outputBytes <= templateByteLimit else {
      throw templateError("template output exceeds 4 MiB per row")
    }
    output.append(text)
  }
}
