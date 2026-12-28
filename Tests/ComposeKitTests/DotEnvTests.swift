import Foundation
import Testing

@testable import ComposeKit

struct DotEnvTests {
  @Test func nullDeviceSuppressesProjectDefaultsWithoutClearingExplicitFiles() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "DEFAULT=from-project")
    try fixture.write("values.env", "EXPLICIT=from-file")
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          environment: {DEFAULT: "${DEFAULT:-absent}", EXPLICIT: "${EXPLICIT:-absent}"}
      """)
    #expect(try fixture.config([])["services"]["app"]["environment"]["DEFAULT"] == "from-project")
    let empty = try fixture.config(["--env-file", "/dev/null"])
    #expect(empty["services"]["app"]["environment"] == ["DEFAULT": "absent", "EXPLICIT": "absent"])
    for files in ["values.env,/dev/null", "/dev/null,values.env"] {
      let project = try fixture.config([], environment: ["COMPOSE_ENV_FILES": files])
      #expect(
        project["services"]["app"]["environment"] == [
          "DEFAULT": "absent", "EXPLICIT": "from-file",
        ])
    }
  }

  @Test func nullDeviceActsAsAnEmptyServiceFileAndStillValidatesTheFormat() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try FileManager.default.createSymbolicLink(
      at: fixture.directory.appendingPathComponent("empty.env"),
      withDestinationURL: URL(fileURLWithPath: "/dev/null"))
    try fixture.write("values.env", "VALUE=preserved")
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          env_file: [values.env, {path: /dev/null, format: raw}, empty.env]
          label_file: [/dev/null, values.env, empty.env]
      """)
    let app = try fixture.config([])["services"]["app"]
    #expect(app["environment"] == ["VALUE": "preserved"])
    #expect(app["labels"] == ["VALUE": "preserved"])
    for entry in ["{path: /dev/null, format: unknown}", "{path: ., required: false}"] {
      try fixture.write("compose.yaml", "services: {app: {image: alpine, env_file: [\(entry)]}}")
      let result = try fixture.invoke(["config", "--quiet"])
      #expect(result.status == 1)
      #expect(!result.error.isEmpty)
    }
  }

  @Test func configUsesComposeQuotingAndWhitespaceForAllDotEnvSources() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          env_file: values.env
          label_file: values.env
          environment: {FROM_PROJECT: "$TEXT"}
      """)
    try fixture.write(
      "values.env",
      """
      export\tTEXT = \u{2003}hello\u{2003} # comment
      IN\tKEY=tab
      WITH\u{a0}SPACE = value
      export\u{a0}NAME=literal
      ESCAPES="\\0,\\01,\\012,\\0123,\\0891,\\0777"
      """)
    let service = try fixture.config(["--env-file", "values.env"])["services"]["app"]
    for field in ["labels", "environment"] {
      let values = service[field]
      #expect(values["TEXT"] == "\u{2003}hello")
      #expect(values["IN\tKEY"] == "tab")
      #expect(values["WITH\u{a0}SPACE"] == "value")
      #expect(values["export\u{a0}NAME"] == "literal")
      #expect(values["ESCAPES"] == "\\,\\1,\\12,S,\\891,\\777")
    }
    #expect(service["environment"]["FROM_PROJECT"] == "\u{2003}hello")
  }

  @Test(arguments: ["export\nNAME=ok", "NAME\u{2003}=value", "TWO WORDS=bad"])
  func configRejectsInvalidDotEnvKeys(_ input: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: {app: {image: alpine, env_file: values.env}}")
    try fixture.write("values.env", input)
    let result = try fixture.invoke(["config", "--format=json"])
    #expect(result.status == 1 && result.output.isEmpty)
    #expect(result.error.contains("values.env"))
  }

  @Test func rawEnvFileLimitsCountBytesBeforeTrimmingEachLine() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      "services: {app: {image: alpine, env_file: [{path: values.env, format: raw}]}}")
    let value = String(repeating: "\u{e9}", count: 32_765)
    let boundary = "\u{FEFF}A=" + value
    try fixture.write("values.env", boundary + "\nB=ok")
    let environment = try fixture.config([])["services"]["app"]["environment"]
    #expect(environment["A"].string?.utf8.count == 65_530)
    #expect(environment["B"] == "ok")
    for line in [boundary + "x", boundary + "\r\n", "C=1\n    A=" + value + "\n"] {
      try fixture.write("values.env", line)
      let result = try fixture.invoke(["config", "--quiet"])
      #expect(result.status == 1)
      #expect(result.error.contains("values.env"))
    }
    try fixture.write("compose.yaml", "services: {app: {image: alpine, env_file: values.env}}")
    #expect(try fixture.invoke(["config", "--quiet"]).status == 0)
  }

  @Test func loadsComposeAssignmentsAndOnlyReturnsDeclaredVariables() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("service.env")
    let contents = #"""
      # ignored
      export LOCAL = file
      spaced.key : value # removed
      NOSPACE=value#literal
      EMPTY=
      USED=$LOCAL
      CHECK=${MISSING:-${LOCAL}}
      LITERAL='let\'s keep $LOCAL and \n'
      DOUBLE="quoted \"$LOCAL\" \${LOCAL} \t \0123 \x20" # removed
      UNQUOTED=plain\t$LOCAL
      MULTILINE='first
      second'
      INHERITED
      MISSING
      """#
    try Data(("\u{FEFF}" + contents).utf8).write(to: file)
    let values = try DotEnv.load(
      file, environment: ["LOCAL": "host", "INHERITED": "", "UNDECLARED": "not copied"])
    #expect(
      values == [
        "LOCAL": "file", "spaced.key": "value", "NOSPACE": "value#literal", "EMPTY": "",
        "USED": "host", "CHECK": "host", "LITERAL": "let's keep $LOCAL and \\n",
        "DOUBLE": "quoted \"host\" ${LOCAL} \t S \\x20", "UNQUOTED": "plain\\thost",
        "MULTILINE": "first\nsecond", "INHERITED": "",
      ])
  }

  @Test func readsRawValuesWithQuotesCommentsAndWhitespaceIntact() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("raw.env")
    let contents =
      "\u{FEFF}# ignored\r\n  KEY= \"$VAR # text\" \r\nEQUALS=a=b\r\nEMPTY=\r\nVAR\r\nUNSET"
    try Data(contents.utf8).write(to: file)
    #expect(
      try DotEnv.load(file, environment: ["VAR": "host"], raw: true) == [
        "KEY": " \"$VAR # text\" ", "EQUALS": "a=b", "EMPTY": "", "VAR": "host",
      ])
  }

  @Test func rejectsMalformedFiles() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("bad.env")
    try Data("BROKEN='unterminated".utf8).write(to: file)
    #expect(throws: ComposeError.self) { try DotEnv.load(file, environment: [:]) }
    try Data("INVALID KEY=one".utf8).write(to: file)
    #expect(throws: ComposeError.self) { try DotEnv.load(file, environment: [:], raw: true) }
  }
}

func envFixtureDirectory() throws -> URL {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    "compose-env-\(UUID().uuidString)", isDirectory: true
  )
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  return directory
}
