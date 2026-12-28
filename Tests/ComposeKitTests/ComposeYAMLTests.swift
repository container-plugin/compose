import Testing

@testable import ComposeKit

struct ComposeYAMLTests {
  @Test func parsesDocumentsAndPreservesScalarTypes() throws {
    let documents = try ComposeYAML.parse(
      """
      ---
      x-example:
        - false
        - 'false'
        - yes
        - 0755
        - 0o755
        - 0x20
        - -3.25
        - 1e3
        - 2026-12-25
        - 1:20
        - !!str 42
        - null
        - ""
      ---
      # an empty document
      ---
      services: {web: {image: busybox}}
      """)
    #expect(documents.count == 2)
    #expect(
      documents.first?["x-example"] == [
        false, "false", "yes", 493, 493, 32, .double(-3.25), .double(1_000), "2026-12-25",
        "1:20", "42", .null, "",
      ])
    #expect(documents.last?["services"]["web"]["image"] == "busybox")
    #expect(try ComposeYAML.parse("").isEmpty)
  }

  @Test func mergesAnchorsWithYamlPrecedence() throws {
    let values = try ComposeYAML.parse(
      """
      x-default: &default {image: busybox, user: first, init: true}
      x-other: &other {user: second, tty: true}
      x-helpers: &helpers [*default, *other]
      x-key: &key image
      services:
        a:
          *key: alpine
          <<: *helpers
          "<<": literal
        b:
          <<: {image: scratch}
          init: false
      """)
    #expect(
      values.first?["services"] == [
        "a": ["image": "alpine", "user": "first", "init": true, "tty": true, "<<": "literal"],
        "b": ["image": "scratch", "init": false],
      ])
  }

  @Test func parsesScalarAndContainerOverrideTags() throws {
    let values = try ComposeYAML.parse(
      """
      environment:
        FOO: !reset null
        COUNT: !override 2
        TEXT: !override 'false'
      volumes: !override [name:/data]
      ports: !reset []
      label: !override {io.example: yes}
      """)
    let doc = try #require(values.first)
    #expect(
      doc["environment"] == [
        "FOO": .reset(.null), "COUNT": .overrideValue(2), "TEXT": .overrideValue("false"),
      ])
    #expect(doc["volumes"] == .overrideValue(["name:/data"]))
    #expect(doc["ports"] == .reset([]))
    #expect(doc["label"] == .overrideValue(["io.example": "yes"]))
  }

  @Test(arguments: [
    "services: {}\nservices: {}",
    "services: {}\n'services': {}",
    "x-value: *unknown",
    "x-value: &loop [*loop]",
    "x-value: &anchored {a: b}\n---\nx-other: *anchored",
    "x-value: {<<: [value]}",
    "x-value: {[[complex, key]]: value}",
    "x-value: &complex [a]\nx-other: {*complex : value}",
    "x-value: .inf",
    "x-value: !!bool nope",
    "x-value: 9999999999999999999999999",
    "x-value: [",
  ])
  func rejectsMalformedDocuments(_ text: String) {
    #expect(throws: ComposeError.self) { try ComposeYAML.parse(text) }
  }

  @Test func boundsAliasExpansionAndNesting() {
    var lines = ["x-0: &a0 [a]"]
    for index in 1...9 {
      let aliases = Array(repeating: "*a\(index - 1)", count: 8).joined(separator: ", ")
      lines.append("x-\(index): &a\(index) [\(aliases)]")
    }
    #expect(throws: ComposeError.self) { try ComposeYAML.parse(lines.joined(separator: "\n")) }

    let nested = String(repeating: "[", count: 150) + "a" + String(repeating: "]", count: 150)
    #expect(throws: ComposeError.self) { try ComposeYAML.parse("x: " + nested) }
  }

  @Test func rendersValidDeterministicYamlWithStableTypes() throws {
    let input: Value = [
      "z": ["null", "yes", "true", "2026-12-25", "0755", "", "<<", "line\nline", "a\u{0000}b"],
      "a": ["true": true, "null": .null, "<<": .double(0.0), "n": -9],
    ]
    let yaml = try ComposeYAML.render(input)
    #expect(yaml.hasPrefix("a:\n"))
    #expect(try ComposeYAML.parse(yaml) == [input])
    #expect(try ComposeYAML.render(input) == yaml)
  }
}
