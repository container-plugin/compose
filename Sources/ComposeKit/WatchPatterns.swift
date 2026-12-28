import Foundation

struct WatchPatterns {
  private struct Pattern {
    let negate: Bool
    let absolute: Bool
    let expression: NSRegularExpression
    let literalPrefix: String
    let hasWildcard: Bool

    func matches(relative: String, absolute absolutePath: String?) -> Bool {
      guard let path = absolute ? absolutePath : relative else { return false }
      return expression.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }

    func mayMatchBelow(relative: String, absolute absolutePath: String?) -> Bool {
      guard let path = absolute ? absolutePath : relative else { return false }
      return literalPrefix.hasPrefix(path + "/")
        || (hasWildcard
          && (literalPrefix.isEmpty || path == literalPrefix || path.hasPrefix(literalPrefix + "/")))
    }
  }

  private let patterns: [Pattern]

  init(_ entries: [String], absolutePaths: Bool = false) throws {
    patterns = try entries.compactMap { entry in
      var entry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
      if entry.isEmpty || entry == "." { return nil }
      let negate = entry.hasPrefix("!")
      if negate { entry = entry.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines) }
      let absolute = absolutePaths && entry.hasPrefix("/")
      var components: [Substring] = []
      for part in entry.split(separator: "/") {
        switch part {
        case ".": continue
        case ".." where !components.isEmpty: components.removeLast()
        default: components.append(part)
        }
      }
      guard !components.isEmpty || !negate else {
        throw ComposeError("invalid watch pattern '\(entry)'")
      }
      guard !components.isEmpty else { return nil }
      do {
        let wildcard = components.firstIndex { $0.contains { "*?[\\".contains($0) } }
        let prefix = components.prefix(wildcard ?? components.endIndex).joined(separator: "/")
        let path = components.joined(separator: "/")
        return Pattern(
          negate: negate, absolute: absolute,
          expression: try Self.regex(absolute ? "/" + path : path),
          literalPrefix: absolute && !prefix.isEmpty ? "/" + prefix : prefix,
          hasWildcard: wildcard != nil)
      } catch {
        throw ComposeError("invalid watch pattern '\(entry)'")
      }
    }
  }

  func matches(_ path: String, absolutePath: String? = nil) -> Bool {
    var matched = false
    for pattern in patterns where pattern.matches(relative: path, absolute: absolutePath) {
      matched = !pattern.negate
    }
    return matched
  }

  func excludesTree(_ path: String, absolutePath: String? = nil) -> Bool {
    matches(path, absolutePath: absolutePath)
      && !patterns.contains {
        $0.negate && $0.mayMatchBelow(relative: path, absolute: absolutePath)
      }
  }

  private static func regex(_ pattern: String) throws -> NSRegularExpression {
    var result = "\\A"
    var chars = pattern[...]
    while let char = chars.popFirst() {
      switch char {
      case "*" where chars.first == "*":
        while chars.first == "*" { chars.removeFirst() }
        if chars.first == "/" {
          chars.removeFirst()
          result += "(?:.*/)?"
        } else {
          result += ".*"
        }
      case "*": result += "[^/]*"
      case "?": result += "[^/]"
      case "\\":
        guard let literal = chars.popFirst() else {
          throw ComposeError("missing character after escape")
        }
        result += NSRegularExpression.escapedPattern(for: String(literal))
      case "[":
        guard let closing = chars.firstIndex(of: "]"), closing != chars.startIndex else {
          throw ComposeError("unclosed or empty character class")
        }
        let contents = chars[..<closing]
        guard contents != "^" else { throw ComposeError("empty character class") }
        result += "(?!/)[" + contents + "]"
        chars = chars[chars.index(after: closing)...]
      default: result += NSRegularExpression.escapedPattern(for: String(char))
      }
    }
    return try NSRegularExpression(
      pattern: result + "(?:/.*)?\\z", options: .dotMatchesLineSeparators)
  }
}

struct WatchDockerIgnore {
  let root: String
  let patterns: WatchPatterns
  let dockerfileName: String?

  init?(build: Value, directory: URL) throws {
    guard let context = build["context"].string ?? build.string,
      !context.contains("://"), context != "-",
      !["service:", "github.com/", "git@"].contains(where: { context.hasPrefix($0) })
    else { return nil }
    let location = URL(fileURLWithPath: absolutePath(context, relativeTo: directory))
      .resolvingSymlinksInPath()
    root = location.path
    let dockerfile = absolutePath(build["dockerfile"].string ?? "Dockerfile", relativeTo: location)
    let inline = !build["dockerfile_inline"].isNull
    dockerfileName = inline ? nil : (dockerfile as NSString).lastPathComponent
    var candidates = [location.appendingPathComponent(".dockerignore").path]
    if !inline { candidates.insert(dockerfile + ".dockerignore", at: 0) }
    var entries: [String] = []
    for filename in candidates {
      do {
        let text = try String(contentsOfFile: filename, encoding: .utf8)
        entries = text.trimmingPrefix("\u{FEFF}").split(whereSeparator: \.isNewline)
          .filter { !$0.hasPrefix("#") }.map(String.init)
        break
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {}
    }
    patterns = try WatchPatterns(entries)
  }

  func matches(_ path: String, entireTree: Bool = false) -> Bool {
    let prefix = root == "/" ? "/" : root + "/"
    guard path.hasPrefix(prefix) else { return false }
    let relative = String(path.dropFirst(prefix.count))
    return entireTree ? patterns.excludesTree(relative) : patterns.matches(relative)
  }
}
