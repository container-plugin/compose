import CryptoKit
import Foundation

typealias Object = [String: Value]

enum Value: Hashable, Sendable, Codable {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  case string(String)
  case array([Value])
  case object(Object)
  indirect case reset(Value)
  indirect case overrideValue(Value)

  var object: Object {
    guard case .object(let values) = self else { return [:] }
    return values
  }

  var array: [Value] {
    guard case .array(let values) = self else { return [] }
    return values
  }

  var strings: [String] {
    if let string { return [string] }
    return array.compactMap(\.string)
  }

  var string: String? {
    switch self {
    case .string(let value): return value
    case .int(let value): return String(value)
    case .double(let value): return String(value)
    case .bool(let value): return String(value)
    default: return nil
    }
  }

  var scalarText: String? {
    guard case .double = self, let text = string, text.hasSuffix(".0") else { return string }
    return String(text.dropLast(2))
  }

  var assignmentText: String? {
    guard case .double(let number) = self, number.isFinite, abs(number) >= 1_000_000,
      let text = scalarText, !text.contains("e")
    else { return scalarText }
    let magnitude = text.drop(while: { $0 == "-" })
    let exponent = magnitude.prefix(while: { $0 != "." }).count - 1
    let digits = magnitude.filter { $0 != "." }
    let fractionalDigits = digits.reversed().drop(while: { $0 == "0" }).reversed().dropFirst()
    let fraction = fractionalDigits.isEmpty ? "" : ".\(String(fractionalDigits))"
    let power = exponent < 10 ? "0\(exponent)" : String(exponent)
    return "\(number < 0 ? "-" : "")\(digits.prefix(1))\(fraction)e+\(power)"
  }

  var bool: Bool? {
    switch string?.lowercased() {
    case "true", "yes", "on", "1": return true
    case "false", "no", "off", "0": return false
    default: return nil
    }
  }

  var int: Int? { string.flatMap(Int.init) }
  var isNull: Bool { self == .null }

  subscript(key: String) -> Value {
    get { object[key] ?? .null }
    set {
      var values = object
      values[key] = newValue
      self = .object(values)
    }
  }

  init(from decoder: Decoder) throws {
    let source = try decoder.singleValueContainer()
    if source.decodeNil() {
      self = .null
    } else if let value = try? source.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? source.decode(Int.self) {
      self = .int(value)
    } else if let value = try? source.decode(Double.self) {
      self = .double(value)
    } else if let value = try? source.decode(String.self) {
      self = .string(value)
    } else if let value = try? source.decode([Value].self) {
      self = .array(value)
    } else {
      self = .object(try source.decode(Object.self))
    }
  }

  func encode(to encoder: Encoder) throws {
    var destination = encoder.singleValueContainer()
    switch self {
    case .null: try destination.encodeNil()
    case .bool(let value): try destination.encode(value)
    case .int(let value): try destination.encode(value)
    case .double(let value): try destination.encode(value)
    case .string(let value): try destination.encode(value)
    case .array(let values): try destination.encode(values)
    case .object(let values): try destination.encode(values)
    case .reset, .overrideValue:
      throw ComposeError("unresolved Compose merge directive")
    }
  }

  func json(pretty: Bool = false) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if pretty { encoder.outputFormatting.insert(.prettyPrinted) }
    return String(decoding: try encoder.encode(self), as: UTF8.self)
  }

  static func parseJSON(_ text: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(text.utf8))
  }
}

extension Value: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByBooleanLiteral,
  ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  init(stringLiteral value: String) { self = .string(value) }
  init(integerLiteral value: Int) { self = .int(value) }
  init(booleanLiteral value: Bool) { self = .bool(value) }
  init(arrayLiteral elements: Value...) { self = .array(elements) }
  init(dictionaryLiteral elements: (String, Value)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
  }
}

struct ComposeError: Error, CustomStringConvertible, LocalizedError {
  let description: String
  let code: Int32
  var errorDescription: String? { description }

  init(_ message: String, code: Int32 = 1) {
    description = message
    self.code = code
  }
}

func warn(_ message: String) {
  TerminalProgress.write(message + "\n")
}

func digest(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

func isWindowsAbsolutePath(_ path: String) -> Bool {
  if path.hasPrefix("\\\\") { return true }
  let bytes = Array(path.utf8.prefix(3))
  return bytes.count == 3 && bytes[1] == 58 && (bytes[2] == 47 || bytes[2] == 92)
    && ((65...90).contains(bytes[0]) || (97...122).contains(bytes[0]))
}

func absolutePath(
  _ path: String, relativeTo base: URL, home: String? = ProcessInfo.processInfo.environment["HOME"]
) -> String {
  let expanded: String
  if path == "~" || path.hasPrefix("~/"), let home, !home.isEmpty {
    expanded = home + path.dropFirst()
  } else {
    expanded = path
  }
  let file =
    expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : base.appendingPathComponent(expanded)
  return file.absoluteURL.standardized.path
}
