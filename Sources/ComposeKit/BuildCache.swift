import Foundation

struct BuildCache {
  let type: String
  let attributes: [String: String]

  init?(_ entry: String) {
    guard let fields = Self.fields(entry) else { return nil }
    if fields.count == 1, let reference = fields.first, !reference.contains("=") {
      type = "registry"
      attributes = ["ref": reference]
      return
    }
    var values: [String: String] = [:]
    for field in fields {
      guard let separator = field.firstIndex(of: "=") else { return nil }
      values[field[..<separator].lowercased()] = String(field[field.index(after: separator)...])
    }
    guard let type = values.removeValue(forKey: "type"), !type.isEmpty else { return nil }
    self.type = type
    attributes = values
  }

  static func nativeExports(
    _ entries: [String], service: String, multiplePlatforms: Bool, inline: Bool
  ) throws -> [String] {
    let field = "service \(service) build.cache_to"
    let invalid = ComposeError("\(field) requires registry references or CSV key=value attributes")
    var exports: [String] = []
    var seen: Set<String> = []
    var includesInline = false
    for entry in entries where !entry.isEmpty {
      guard let specifications = entry.contains("=") ? [entry] : fields(entry) else {
        throw invalid
      }
      for specification in specifications {
        guard let cache = BuildCache(specification) else { throw invalid }
        let value = try cache.nativeArgument(field: field, multiplePlatforms: multiplePlatforms)
        if cache.type == "inline" { includesInline = true }
        if seen.insert(value).inserted { exports.append(value) }
      }
    }
    if inline && !includesInline { exports.append("type=inline") }
    return exports
  }

  private func nativeArgument(field: String, multiplePlatforms: Bool) throws -> String {
    switch type {
    case "inline": break
    case "registry":
      guard !multiplePlatforms else {
        throw ComposeError(
          "\(field) cannot export a registry cache with multiple platforms. Select a named Buildx builder with --builder"
        )
      }
      guard let reference = attributes["ref"], !reference.contains("@"),
        (try? ImageTarget(reference, platform: nil)) != nil
      else { throw ComposeError("\(field) requires a valid registry repository or tag") }
    default:
      throw ComposeError(
        "\(field) requires an inline or registry cache. Select a named Buildx builder with --builder for other cache types"
      )
    }
    let csv = attributes.sorted { $0.key < $1.key }.map { key, value in
      let pair = "\(key)=\(value)"
      if pair.contains(",") || pair.contains("\"") {
        return "\"" + pair.replacingOccurrences(of: "\"", with: "\"\"") + "\""
      }
      return pair
    }
    let value = (["type=\(type)"] + csv).joined(separator: ",")
    guard value.utf8.allSatisfy({ (32...126).contains($0) }) else {
      throw ComposeError("\(field) requires printable ASCII attributes for the Apple builder")
    }
    return value
  }

  private static func fields(_ entry: String) -> [String]? {
    var remaining = entry[...]
    if remaining.last == "\n" || remaining.last == "\r\n" { remaining = remaining.dropLast() }
    guard !remaining.isEmpty else { return nil }
    var fields: [String] = []
    let field = #/(?<text>"(?:[^"]|"")*"|[^",]*)(?<separator>,|\z)/#
    while let match = remaining.prefixMatch(of: field) {
      let text =
        match.text.hasPrefix("\"")
        ? match.text.dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"")
        : String(match.text)
      fields.append(text)
      if match.separator.isEmpty { return fields }
      remaining = remaining[match.range.upperBound...]
    }
    return nil
  }
}
