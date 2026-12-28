import Testing

@testable import ComposeKit

struct InterpolationTests {
  @Test func environmentNamesUseTheirExactSpelling() throws {
    var interpolation = Interpolation(environment: ["K": "latin", "\u{17f}": "long"])
    #expect(
      try interpolation.expandString("${\u{212a}:-fallback} $K $\u{17f}") == "fallback latin long")
  }

  @Test func expandsFallbackAndAlternateExpressions() throws {
    var interpolation = Interpolation(environment: ["SET": "have", "EMPTY": ""])
    let expressions = [
      "${SET:-default}": "have",
      "${EMPTY:-default}": "default",
      "${EMPTY-default}": "",
      "${MISSING-default}": "default",
      "${SET:+${MISSING:-alternate}}": "alternate",
      "${EMPTY:+alternate}": "",
      "${EMPTY+alternate}": "alternate",
      "${MISSING+alternate}": "",
      "${MISSING:-${EMPTY:-${SET:+nested}}}": "nested",
      "${SET:-${MISSING:?ignored}}": "have",
      "${MISSING:+${MISSING:?ignored}}": "",
      "${MISSING:-{unexpanded} $$$SET}": "{unexpanded} $have",
    ]
    for (expression, result) in expressions {
      #expect(try interpolation.expandString(expression) == result)
    }
  }

  @Test func distinguishesEmptyFromMissingForRequiredExpressions() throws {
    var interpolation = Interpolation(environment: ["EMPTY": "", "REASON": "supply a value"])
    #expect(try interpolation.expandString("${EMPTY?unused}") == "")
    #expect(throws: ComposeError.self) {
      try interpolation.expandString("${EMPTY:?${REASON}}")
    }
    #expect(throws: ComposeError.self) {
      try interpolation.expandString("${MISSING?}")
    }
    #expect(throws: ComposeError.self) {
      try interpolation.expandString("${MISSING:unknown}")
    }
  }

  @Test func expandsValuesButPreservesKeysAndMergeTags() throws {
    var interpolation = Interpolation(environment: ["ARG": "value", "PRESET": "$IGNORED"])
    let input: Value = [
      "${KEY}": [.overrideValue("$ARG"), .reset("${PRESET}"), "$${LITERAL}", "$1/$", 1, .null]
    ]
    let expected: Value = [
      "${KEY}": [.overrideValue("value"), .reset("$IGNORED"), "${LITERAL}", "$1/$", 1, .null]
    ]
    #expect(try interpolation.expand(input) == expected)
  }
}
