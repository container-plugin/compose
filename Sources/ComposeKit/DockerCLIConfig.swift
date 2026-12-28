import Foundation

struct DockerCLIConfig {
  var detachKeys: String?
  var psFormat: String?
  var statsFormat: String?

  private enum Preference: String, CaseIterable {
    case detachKeys, psFormat, statsFormat
  }

  static func read() -> Self? {
    let environment = ProcessInfo.processInfo.environment
    let home =
      environment["HOME"].flatMap { $0.isEmpty ? nil : $0 }
      ?? FileManager.default.homeDirectoryForCurrentUser.path
    let path = environment["DOCKER_CONFIG"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.docker"
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")) else {
      return nil
    }
    let contents = data.drop(while: { " \t\r\n".utf8.contains($0) })
    guard !contents.isEmpty, !contents.starts(with: "null".utf8) else { return nil }
    guard let fields = orderedFields(in: contents) else {
      warn("WARNING: Error parsing config file (config.json): expected a JSON object")
      return nil
    }
    var config = Self()
    var invalid: Preference?
    for field in fields {
      guard let (key, value) = field.first, !(value is NSNull),
        let preference = Preference.allCases.first(where: {
          $0.rawValue.lowercased() == key.lowercased()
        })
      else { continue }
      guard let string = value as? String else {
        invalid = invalid ?? preference
        continue
      }
      switch preference {
      case .detachKeys: config.detachKeys = string
      case .psFormat: config.psFormat = string
      case .statsFormat: config.statsFormat = string
      }
    }
    if let invalid {
      warn(
        "WARNING: Error parsing config file (config.json): expected a string for \(invalid.rawValue)"
      )
    }
    return config
  }

  // Docker reads one object in file order. A JSON dictionary would collapse duplicate keys.
  private static func orderedFields(in data: Data) -> [[String: Any]]? {
    guard data.first == UInt8(ascii: "{") else { return nil }
    var fields = Data("[".utf8)
    var depth = 0
    var quoted = false
    var escaped = false
    var previous: UInt8?
    for byte in data {
      if quoted {
        fields.append(byte)
        if !escaped && byte == UInt8(ascii: "\"") { quoted = false }
        escaped = !escaped && byte == UInt8(ascii: "\\")
        continue
      }
      if " \t\r\n".utf8.contains(byte) {
        fields.append(byte)
        continue
      }
      switch byte {
      case UInt8(ascii: "\""): quoted = true
      case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
      case UInt8(ascii: "}"), UInt8(ascii: "]"):
        guard previous != UInt8(ascii: ",") else { return nil }
        depth -= 1
        if depth == 0 {
          guard byte == UInt8(ascii: "}") else { return nil }
          fields.append(contentsOf: "}]".utf8)
          return try? JSONSerialization.jsonObject(with: fields) as? [[String: Any]]
        }
      case UInt8(ascii: ",") where depth == 1:
        guard previous != UInt8(ascii: "{"), previous != byte else { return nil }
        fields.append(contentsOf: "},{".utf8)
        previous = byte
        continue
      default: break
      }
      fields.append(byte)
      previous = byte
    }
    return nil
  }
}
