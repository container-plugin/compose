import CYaml
import Yams

enum ComposeYAML {
  private static let maxDepth = 128
  private static let maxNodes = 250_000
  private static let maxScalarBytes = 64 * 1024 * 1024
  private static let resolver = Result {
    try Resolver.basic
      .appending(.bool, #"^(?:true|True|TRUE|false|False|FALSE)\z"#)
      .appending(
        .int,
        #"^[-+]?(?:[0-9][0-9_]*|0[bB]_*[01][01_]*|0[oO]_*[0-7][0-7_]*|0[xX]_*[0-9a-fA-F][0-9a-fA-F_]*)\z"#
      )
      .appending(
        .float,
        #"^(?:[-+]?(?:[0-9][0-9_]*(?:\.[0-9_]*)?|\.[0-9][0-9_]*)(?:[eE][-+]?[0-9][0-9_]*)?|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN))\z"#
      )
      .appending(.null)
      .appending(.merge)
  }

  static func parse(_ text: String) throws -> [Value] {
    if text.isEmpty { return [] }
    let resolver = try Self.resolver.get()
    try validateStructure(text)
    do {
      let parser = try Parser(yaml: text, resolver: resolver, encoding: .utf8)
      var converter = Converter(resolver: resolver)
      var documents: [Value] = []
      while let root = try parser.nextRoot() {
        if root.scalar?.string.isEmpty == true && root.tag.rawValue == Tag.Name.null.rawValue {
          continue
        }
        documents.append(try converter.value(root, depth: 0))
      }
      return documents
    } catch let error as YamlError {
      throw ComposeError("Invalid Compose YAML: \(error)")
    }
  }

  static func render(_ value: Value, preservingDirectives: Bool = false) throws -> String {
    let resolver = try Self.resolver.get()
    func scalar(_ text: String, _ name: Tag.Name, _ directive: Tag?) -> Node {
      let node = Node(text, Tag(.implicit, resolver), .plain)
      let quote =
        name == .str
        && (node.tag.rawValue != name.rawValue
          || Node(text, .implicit, .plain).tag.rawValue != name.rawValue)
      return Node(text, directive ?? Tag(name), quote ? .doubleQuoted : .any)
    }
    func encode(_ value: Value, tag: Tag? = nil) throws -> Node {
      switch value {
      case .null: return scalar("null", .null, tag)
      case .bool(let value): return scalar(String(value), .bool, tag)
      case .int(let value): return scalar(String(value), .int, tag)
      case .double(let value):
        if !value.isFinite { throw ComposeError("Cannot render a non-finite YAML number") }
        return scalar(String(value), .float, tag)
      case .string(let value): return scalar(value, .str, tag)
      case .array(let values): return Node(try values.map { try encode($0) }, tag ?? .implicit)
      case .object(let object):
        return Node(
          try object.sorted { $0.key < $1.key }.map {
            (scalar($0.key, .str, nil), try encode($0.value))
          },
          tag ?? .implicit
        )
      case .reset(let inner) where preservingDirectives: return try encode(inner, tag: "!reset")
      case .overrideValue(let inner) where preservingDirectives:
        return try encode(inner, tag: "!override")
      case .reset, .overrideValue:
        throw ComposeError("Cannot render an unapplied Compose override tag")
      }
    }
    return try Yams.serialize(node: encode(value), indent: 2, width: -1, allowUnicode: true)
  }

  private static func invalid(_ message: String, at node: Node) -> ComposeError {
    ComposeError("Invalid Compose YAML\(node.mark.map { " at \($0)" } ?? ""): \(message)")
  }

  // Yams checks duplicate keys before returning its tree. Reject complex keys here,
  // before hashing an aliased collection can expand work beyond the node budget.
  private static func validateStructure(_ text: String) throws {
    enum Collection {
      case sequence, mappingKey, mappingValue
    }
    try Array(text.utf8).withUnsafeBufferPointer { bytes in
      var parser = yaml_parser_t()
      guard yaml_parser_initialize(&parser) == 1 else {
        throw ComposeError("Unable to initialize YAML parser")
      }
      defer { yaml_parser_delete(&parser) }
      yaml_parser_set_encoding(&parser, YAML_UTF8_ENCODING)
      yaml_parser_set_input_string(&parser, bytes.baseAddress, bytes.count)
      var collections: [Collection] = []
      var scalarAnchors: Set<String> = []
      var nodes = 0
      while true {
        var event = yaml_event_t()
        guard yaml_parser_parse(&parser, &event) == 1 else {
          let mark = parser.problem_mark
          let problem = parser.problem.map { String(cString: $0) } ?? "parse error"
          throw ComposeError(
            "Invalid Compose YAML at \(mark.line + 1):\(mark.column + 1): \(problem)")
        }
        defer { yaml_event_delete(&event) }
        let mark = event.start_mark
        let location = "\(mark.line + 1):\(mark.column + 1)"
        switch event.type {
        case YAML_STREAM_END_EVENT:
          return
        case YAML_DOCUMENT_START_EVENT:
          scalarAnchors.removeAll(keepingCapacity: true)
        case YAML_MAPPING_END_EVENT, YAML_SEQUENCE_END_EVENT:
          collections.removeLast()
        case YAML_SCALAR_EVENT, YAML_ALIAS_EVENT, YAML_MAPPING_START_EVENT,
          YAML_SEQUENCE_START_EVENT:
          nodes += 1
          guard nodes <= maxNodes, collections.count <= maxDepth else {
            throw ComposeError(
              "Invalid Compose YAML at \(location): document is too large or deeply nested")
          }
          let isScalar = event.type == YAML_SCALAR_EVENT
          let isAlias = event.type == YAML_ALIAS_EVENT
          if collections.last == .mappingKey {
            let aliasName = isAlias ? event.data.alias.anchor.map { String(cString: $0) } : nil
            guard isScalar || aliasName.map(scalarAnchors.contains) == true else {
              throw ComposeError(
                "Invalid Compose YAML at \(location): mapping keys must be strings")
            }
            collections[collections.count - 1] = .mappingValue
          } else if collections.last == .mappingValue {
            collections[collections.count - 1] = .mappingKey
          }
          switch event.type {
          case YAML_SCALAR_EVENT:
            if let anchor = event.data.scalar.anchor {
              scalarAnchors.insert(String(cString: anchor))
            }
          case YAML_MAPPING_START_EVENT:
            collections.append(.mappingKey)
            if let anchor = event.data.mapping_start.anchor {
              scalarAnchors.remove(String(cString: anchor))
            }
          case YAML_SEQUENCE_START_EVENT:
            collections.append(.sequence)
            if let anchor = event.data.sequence_start.anchor {
              scalarAnchors.remove(String(cString: anchor))
            }
          default:
            break
          }
        default:
          break
        }
      }
    }
  }

  private struct Converter {
    let resolver: Resolver
    private var nodesRemaining = maxNodes
    private var bytesRemaining = maxScalarBytes

    init(resolver: Resolver) {
      self.resolver = resolver
    }

    mutating func value(_ node: Node, depth: Int) throws -> Value {
      try consume(node, depth: depth)
      let tag = Tag.Name(rawValue: node.tag.rawValue)
      let reset = tag.rawValue == "!reset"
      let override = tag.rawValue == "!override"
      let custom = tag.rawValue.hasPrefix("!") && !reset && !override
      let resolved: Value
      switch node {
      case .scalar(let scalar):
        let name: Tag.Name
        if reset || override {
          name = scalar.style == .plain ? inferredTag(scalar.string) : .str
        } else {
          name = custom ? .str : tag
        }
        resolved = try scalarValue(scalar.string, tag: name, at: node)
      case .mapping(let mapping):
        guard tag == .map || reset || override || custom else {
          throw invalid("unsupported tag \(tag.rawValue)", at: node)
        }
        var explicit: Object = [:]
        var inherited: Object = [:]
        for (key, child) in mapping {
          try consume(key, depth: depth + 1)
          let keyTag = Tag.Name(rawValue: key.tag.rawValue)
          guard let name = key.scalar?.string, keyTag == .str || keyTag == .merge else {
            throw invalid("mapping keys must be strings", at: key)
          }
          if keyTag == .merge {
            let defaults = try value(child, depth: depth + 1)
            let sources = if case .array(let sources) = defaults { sources } else { [defaults] }
            for source in sources {
              guard case .object(let fields) = source else {
                throw invalid(
                  "merge key << requires a mapping or a sequence of mappings", at: child)
              }
              inherited.merge(fields) { first, _ in first }
            }
          } else {
            guard explicit[name] == nil else { throw invalid("duplicate key '\(name)'", at: key) }
            explicit[name] = try value(child, depth: depth + 1)
          }
        }
        resolved = .object(inherited.merging(explicit) { _, value in value })
      case .sequence(let sequence):
        guard tag == .seq || reset || override || custom else {
          throw invalid("unsupported tag \(tag.rawValue)", at: node)
        }
        resolved = .array(try sequence.map { try value($0, depth: depth + 1) })
      case .alias:
        throw invalid("unresolved alias", at: node)
      }
      if reset { return .reset(resolved) }
      if override { return .overrideValue(resolved) }
      return resolved
    }

    private mutating func consume(_ node: Node, depth: Int) throws {
      nodesRemaining -= 1
      bytesRemaining -= node.scalar?.string.utf8.count ?? 0
      guard nodesRemaining >= 0, bytesRemaining >= 0, depth <= maxDepth else {
        throw invalid("alias expansion or nesting exceeds the YAML size limit", at: node)
      }
    }

    private func inferredTag(_ text: String) -> Tag.Name {
      Tag.Name(rawValue: Node(text, Tag(.implicit, resolver), .plain).tag.rawValue)
    }

    private func scalarValue(_ text: String, tag: Tag.Name, at node: Node) throws -> Value {
      switch tag {
      case .str, .merge: return .string(text)
      case .null:
        if inferredTag(text) == .null { return .null }
      case .bool:
        if inferredTag(text) == .bool { return .bool(text.lowercased() == "true") }
      case .int:
        if inferredTag(text) == .int {
          let normalized = text.filter { $0 != "_" }
          let sign = normalized.first == "-" ? "-" : ""
          let digits =
            normalized.first == "+" || !sign.isEmpty ? normalized.dropFirst() : normalized[...]
          let prefix = String(digits.prefix(2)).lowercased()
          let radix = ["0b": 2, "0o": 8, "0x": 16][prefix]
          let number: Int?
          if let radix {
            number = Int(sign + digits.dropFirst(2), radix: radix)
          } else if digits.hasPrefix("0"), digits.allSatisfy({ ("0"..."7").contains($0) }) {
            number = Int(normalized, radix: 8)
          } else {
            number = Int(normalized)
          }
          if let number { return .int(number) }
          throw invalid("integer exceeds the supported range", at: node)
        }
      case .float:
        if let number = Double(text.filter({ $0 != "_" })), number.isFinite {
          return .double(number)
        }
      default:
        throw invalid("unsupported tag \(tag.rawValue)", at: node)
      }
      throw invalid("invalid or unsupported \(tag.rawValue) scalar", at: node)
    }
  }
}
