import Foundation
import Testing

@testable import ComposeKit

struct ConfigVariablesTests {
  @Test(
    arguments: [
      "env_file: null", "env_file: [{path: null}]", "label_file: [false]",
      "ulimits: {nofile: null}", "ulimits: {custom: []}", "gpus: false",
    ], [[], ["--no-normalize"]])
  func variablesRejectsInvalidInitDeclarations(_ declaration: String, _ flags: [String]) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      "services: {app: {image: alpine, pre_start: [{\(declaration)}]}}")
    let result = try fixture.invoke(["config", "--variables", "--format=json"] + flags)
    #expect(result.status != 0)
    #expect(result.error.contains("pre_start"))
  }

  @Test func variablesMergesInitGPUsAndRejectsNullLoggingDuringInheritance() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let arguments = ["config", "--variables", "--format=json"]
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          gpus: all
          pre_start: [{gpus: all, command: ["$CMD"]}]
      """)
    let variables = try Value.parseJSON(fixture.succeed(arguments))
    #expect(variables.object.keys.sorted() == ["CMD"])
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          logging: {driver: local}
          pre_start: [{logging: null}]
      """)
    #expect(try fixture.invoke(arguments).status != 0)
    #expect(try fixture.invoke(arguments + ["--no-normalize"]).status == 0)
  }

  @Test func preservesDistinctSpellingsOfCaseFoldedVariableNames() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let kelvin = "\u{212a}"
    let longS = "\u{017f}"
    try """
    services:
      app:
        image: alpine
        environment:
          TEST: "$\(kelvin) ${\(longS):-value} ${K} $a\(kelvin)b ${prefix\(longS):-${NESTED}}"
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    let names = result.output.split(separator: "\n").filter { $0.hasSuffix(": {") }
    let expected = ["K", "a", "prefix", "\(longS):-value", kelvin]
    #expect(names.map { Array($0.utf8) } == expected.map { Array("    \"\($0)\": {".utf8) })
    let config = try run(in: directory, ["--format=json"], variables: false)
    try #require(config.status == 0)
    #expect(
      try Value.parseJSON(config.output)["services"]["app"]["environment"]["TEST"] == " value   ")
  }

  @Test func listsAllOperatorsWithoutResolvingEnvironmentOrRequiredExpressions() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    name: ${IGNORED_NAME:?project name}
    include: [included.yaml]
    services:
      app:
        image: ${REQUIRED:?supply an image}
        env_file: missing-service.env
        depends_on: [absent]
        deploy:
          replicas: ${COUNT?need a count}
          labels: ["${DEPLOY_LABEL}=value"]
        build:
          args: ["${BUILD_ARG}=value"]
        command:
          - "$SHELL_VALUE"
          - "${FALLBACK:-default} ${UNSET-fallback}"
          - "${PRESENT:+alternate} ${AVAILABLE+present}"
          - "${OUTER:-${INNER:?need a value}}"
          - "${MIXED:-first} ${MIXED-second} ${MIXED+yes} ${MIXED?need it}"
          - "${MIXED:-ignored}"
          - "$${ESCAPED}"
        environment: ["${LIST_KEY}=value", "SOURCE=${SOURCE:-local}", INHERITED]
        labels: {"${MAPPING_KEY}": literal}
        annotations: ["${ANNOTATION}=value"]
        sysctls: ["${SYSCTL}=value"]
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try #"""
    services:
      included:
        profiles: [disabled]
        image: ${INCLUDED:-busybox}
    """#.write(
      to: directory.appendingPathComponent("included.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format", "json", "--environment"])
    #expect(result.status == 0)
    #expect(!result.output.contains("synthetic-shell-value"))
    let model = try Value.parseJSON(result.output)
    #expect(
      model == [
        "ANNOTATION": variable("ANNOTATION"),
        "AVAILABLE": variable("AVAILABLE", presence: "present"),
        "BUILD_ARG": variable("BUILD_ARG"),
        "COUNT": variable("COUNT", required: true),
        "DEPLOY_LABEL": variable("DEPLOY_LABEL"),
        "FALLBACK": variable("FALLBACK", fallback: "default"),
        "INCLUDED": variable("INCLUDED", fallback: "busybox"),
        "INNER": variable("INNER", required: true),
        "LIST_KEY": variable("LIST_KEY"),
        "MIXED": variable("MIXED", fallback: "second", presence: "yes", required: true),
        "OUTER": variable("OUTER", fallback: #"${INNER:?need a value}"#),
        "PRESENT": variable("PRESENT", presence: "alternate"),
        "REQUIRED": variable("REQUIRED", required: true),
        "SHELL_VALUE": variable("SHELL_VALUE"),
        "SOURCE": variable("SOURCE", fallback: "local"),
        "SYSCTL": variable("SYSCTL"),
        "UNSET": variable("UNSET", fallback: "fallback"),
      ])
  }

  @Test func discoversNestedAndMultilineExpressionsUsingComposeBraceBoundaries() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        environment:
          BRACES: "${OUTER:-{{text}} $TAIL}"
          ESCAPES: "${LITERAL:-$${IGNORED} $SHELL_VALUE}"
          MULTILINE: |-
            ${MALFORMED:-line one
            $NEXT ${MORE:+line two}}
          UNBALANCED: "${FALLBACK:-{text} $AFTER"
          LINE_SEPARATORS: "${UNICODE:-<>&\u2028\u2029}"
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "": variable(""),
        "AFTER": variable("AFTER"),
        "FALLBACK": variable("FALLBACK", fallback: "{text"),
        "LITERAL": variable("LITERAL", fallback: #"$${IGNORED} $SHELL_VALUE"#),
        "MORE": variable("MORE", presence: "line two"),
        "NEXT": variable("NEXT"),
        "OUTER": variable("OUTER", fallback: "{{text}"),
        "SHELL_VALUE": variable("SHELL_VALUE"),
        "TAIL": variable("TAIL"),
        "UNICODE": variable("UNICODE", fallback: "<>&\u{2028}\u{2029}"),
      ])
    #expect(result.output.contains(#"<>&\u2028\u2029"#))
    #expect(!result.output.contains("synthetic-shell-value"))
  }

  @Test func rejectsMultilineInterpolationWhenRenderingResolvedConfig() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        environment:
          VARIABLE: |-
            ${SHELL_VALUE:-line one
            line two}
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"], variables: false)
    #expect(result.status == 1)
    #expect(result.output.isEmpty)
  }

  @Test func keepsDefaultsFromTheFirstLineOfALiteralScalar() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        environment:
          LITERAL: |-
            ${CHOICE:-discarded} ${CHOICE:-${NESTED:-first}} ${PRESENT:+first}
            ${CHOICE:-second} ${PRESENT:+second} ${PRESENT:?needed} $${IGNORED}
          FOLDED: >-
            ${FOLDED:-first}
            ${FOLDED:-second}
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "CHOICE": variable("CHOICE", fallback: #"${NESTED:-first}"#),
        "FOLDED": variable("FOLDED", fallback: "second"),
        "NESTED": variable("NESTED", fallback: "first"),
        "PRESENT": variable("PRESENT", presence: "first", required: true),
      ])

    let raw = try run(in: directory, ["--no-interpolate", "--format=json"], variables: false)
    try #require(raw.status == 0)
    let environment = try Value.parseJSON(raw.output)["services"]["app"]["environment"]
    #expect(
      environment["LITERAL"]
        == .string(
          #"""
          ${CHOICE:-discarded} ${CHOICE:-${NESTED:-first}} ${PRESENT:+first}
          ${CHOICE:-second} ${PRESENT:+second} ${PRESENT:?needed} $${IGNORED}
          """#))
    #expect(environment["FOLDED"] == #"${FOLDED:-first} ${FOLDED:-second}"#)
  }

  @Test func permitsScalarVolumesOnlyWhenSkippingNormalization() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("compose.yaml")
    try #"services: {app: {image: alpine, volumes: "${STORAGE:-data}:/data"}}"#.write(
      to: path, atomically: true, encoding: .utf8)
    #expect(try run(in: directory, ["--format=json"]).status == 1)
    let result = try run(in: directory, ["--format=json", "--no-normalize"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == ["STORAGE": variable("STORAGE", fallback: "data")])
  }

  @Test func listsVariablesOnlyFromTheLastShortVolumeAtEachTarget() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        volumes:
          - "${OBSOLETE:-old}:/data"
          - "${CURRENT:-new}:/data"
          - "${OTHER:-another}:/other"
    volumes: {new: {}, another: {}}
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "CURRENT": variable("CURRENT", fallback: "new"),
        "OTHER": variable("OTHER", fallback: "another"),
      ])
  }

  @Test func retainsRecognizedShortVolumeOptionsAlongsideUnknownOptions() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        volumes: ["data:/data:ro,unused,nocopy"]
    volumes: {data: {}}
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"], variables: false)
    try #require(result.status == 0)
    let model = try Value.parseJSON(result.output)
    #expect(
      model["services"]["app"]["volumes"] == [
        [
          "type": "volume", "source": "data", "target": "/data", "read_only": true,
          "volume": ["nocopy": true],
        ]
      ])
  }

  @Test func usesOnlyTheNameFromLegacyExternalResourceDeclarations() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("compose.yaml")
    try #"""
    services:
      app:
        image: alpine
    volumes:
      data:
        external: {name: "${VOLUME:-external}", x-hidden: "${SHELL_VALUE}"}
    """#.write(to: path, atomically: true, encoding: .utf8)
    for flags in [[], ["--no-normalize"]] {
      let result = try run(in: directory, ["--format=json"] + flags)
      try #require(result.status == 0)
      #expect(
        try Value.parseJSON(result.output) == ["VOLUME": variable("VOLUME", fallback: "external")])
    }
    try #"""
    volumes:
      data:
        name: "${NAME}"
        external: {name: "${EXTERNAL}"}
    """#.write(to: path, atomically: true, encoding: .utf8)
    #expect(try run(in: directory, ["--format=json", "--no-normalize"]).status == 1)
  }

  @Test func rendersYamlNumericSyntaxAndLocalTagsInResolvedConfig() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        environment:
          BINARY: 0b100
          HEX: -0x21
          OCTAL: +0o21
          SIGNED_LEGACY_OCTAL: -077
          SEPARATORS: 1_000.5
          TAGGED: !text 123
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"], variables: false)
    try #require(result.status == 0)
    let model = try Value.parseJSON(result.output)
    #expect(
      model["services"]["app"]["environment"] == [
        "BINARY": "4", "HEX": "-33", "OCTAL": "17", "SIGNED_LEGACY_OCTAL": "-63",
        "SEPARATORS": "1000.5", "TAGGED": "123",
      ])
  }

  @Test func rendersMergedVariablesInYAMLAndTable() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: ${REPLACED:?obsolete}
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try #"""
    services:
      app:
        image: ${CURRENT:-busybox}
    """#.write(
      to: directory.appendingPathComponent("compose.override.yaml"), atomically: true,
      encoding: .utf8)
    let quiet = try run(in: directory, ["--format", "yaml", "--quiet", "--output", "unused"])
    #expect(quiet.status == 0 && quiet.output.isEmpty)
    let yaml = try run(in: directory, ["--format", "yaml", "--output", "unused"])
    #expect(yaml.status == 0)
    #expect(
      try ComposeYAML.parse(yaml.output) == [
        [
          "CURRENT": [
            "name": "CURRENT", "defaultvalue": "busybox", "presencevalue": "", "required": false,
          ]
        ]
      ])
    #expect(
      !FileManager.default.fileExists(atPath: directory.appendingPathComponent("unused").path))

    let table = try run(in: directory, ["--format", "table"])
    #expect(table.status == 0)
    #expect(
      table.output
        == "NAME                REQUIRED            DEFAULT VALUE       ALTERNATE VALUE\n"
        + "CURRENT             false               busybox             \n")
    let defaultOutput = try run(in: directory, [])
    #expect(defaultOutput.status == 0)
    #expect(defaultOutput.output == table.output)
  }

  @Test func discoversVariablesInUnassignedBuildContextsWithoutScanningMappingKeys() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app: {build: {additional_contexts: ["$UNASSIGNED"]}}
      other: {build: {additional_contexts: ["$KEY=./$VALUE"]}}
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "UNASSIGNED": variable("UNASSIGNED"), "VALUE": variable("VALUE"),
      ])
  }

  @Test func discoversVariablesInScalarEnvironmentDeclarationsAcrossFiles() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        environment: "SAME=${OLD:-old}"
    jobs:
      task:
        image: alpine
        triggers: {manual: true}
        environment: "LOCAL=${SHELL_VALUE:-from-yaml}"
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try #"""
    services:
      app:
        environment: ["SAME=${NEW:-new}", SHELL_VALUE]
    """#.write(
      to: directory.appendingPathComponent("compose.override.yaml"), atomically: true,
      encoding: .utf8)

    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "NEW": variable("NEW", fallback: "new"),
        "SHELL_VALUE": variable("SHELL_VALUE", fallback: "from-yaml"),
      ])
    #expect(!result.output.contains("synthetic-shell-value"))
    #expect(try run(in: directory, ["--quiet"], variables: false).status == 1)
  }

  @Test(arguments: ["0", #""0""#, #""8080:0""#, #""1-2:0-1""#])
  func rejectsZeroTargetShortPortsWhenListingVariables(_ port: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try "services: {app: {image: alpine, ports: [\(port)]}}".write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    for flags in [[], ["--no-normalize"]] {
      let result = try run(in: directory, ["--format=json"] + flags)
      #expect(result.status == 1)
      #expect(result.output.isEmpty)
    }
  }

  @Test func preservesThePortListWhenAnUninterpolatedShortPortCannotBeParsed() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        ports:
          - "8080:0"
          - 82
          - "${TARGET:-80}"
          - 65536
          - {target: 81, published: "$PUBLISHED"}
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    for flags in [[], ["--no-normalize"]] {
      let raw = try run(
        in: directory, ["--format=json", "--no-interpolate"] + flags, variables: false)
      try #require(raw.status == 0)
      #expect(
        try Value.parseJSON(raw.output)["services"]["app"]["ports"] == [
          "8080:0", 82, #"${TARGET:-80}"#, 65536,
          ["target": 81, "published": "$PUBLISHED", "mode": "ingress", "protocol": "tcp"],
        ])
      let variables = try run(in: directory, ["--format=json"] + flags)
      try #require(variables.status == 0)
      #expect(
        try Value.parseJSON(variables.output) == [
          "PUBLISHED": variable("PUBLISHED"), "TARGET": variable("TARGET", fallback: "80"),
        ])
    }
  }

  @Test func rejectsMissingLongPortTargetEvenWhenAShortPortCannotBeParsed() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"services: {app: {image: alpine, ports: ["$PORT", {published: 8080}]}}"#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let raw = try run(in: directory, ["--format=json", "--no-interpolate"], variables: false)
    #expect(raw.status == 1)
    #expect(raw.output.isEmpty)
    let variables = try run(in: directory, ["--format=json"])
    #expect(variables.status == 1)
    #expect(variables.output.isEmpty)
  }

  @Test func listsOnlyVariablesFromPortBindingsThatSurviveRangeExpansion() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        ports:
          - {host_ip: 0.0.0.0, target: 81, published: "8081", name: "$REMOVED"}
          - {target: 82, published: 8082, name: "$RETAINED"}
          - "8080-8082:80-82"
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(try Value.parseJSON(result.output) == ["RETAINED": variable("RETAINED")])
  }

  @Test func rejectsAZeroTargetInAnEarlierFileBeforeAShortPortCanFallBack() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"services: {app: {image: alpine, ports: ["8080:0"]}}"#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try #"services: {app: {ports: ["$TARGET"]}}"#.write(
      to: directory.appendingPathComponent("compose.override.yaml"), atomically: true,
      encoding: .utf8)

    let raw = try run(in: directory, ["--format=json", "--no-interpolate"], variables: false)
    #expect(raw.status == 1)
    #expect(raw.output.isEmpty)
    let variables = try run(in: directory, ["--format=json"])
    #expect(variables.status == 1)
    #expect(variables.output.isEmpty)
  }

  @Test func keepsAFormerlyExpandedRangeWhenALaterShortPortCannotBeParsed() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        ports:
          - {target: 80, published: "8080", name: "$REMOVED"}
          - "8080-8081:80-81"
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try #"services: {app: {ports: ["$TARGET"]}}"#.write(
      to: directory.appendingPathComponent("compose.override.yaml"), atomically: true,
      encoding: .utf8)

    let raw = try run(in: directory, ["--format=json", "--no-interpolate"], variables: false)
    try #require(raw.status == 0)
    #expect(
      try Value.parseJSON(raw.output)["services"]["app"]["ports"] == [
        ["mode": "ingress", "protocol": "tcp", "published": "8080", "target": 80],
        ["mode": "ingress", "protocol": "tcp", "published": "8081", "target": 81],
        "$TARGET",
      ])
    let variables = try run(in: directory, ["--format=json"])
    try #require(variables.status == 0)
    #expect(try Value.parseJSON(variables.output) == ["TARGET": variable("TARGET")])
  }

  @Test(arguments: [[], ["--no-path-resolution"], ["--no-normalize"]])
  func listsVariablesInCanonicalInitMounts(flags: [String]) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        pre_start:
          - volumes:
              - "${DATA:-data}:${TARGET:-/work}:${MODE:-ro}"
              - "$KEPT:/other:$MALFORMED:extra"
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"] + flags)
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "DATA": variable("DATA", fallback: "data"),
        "TARGET": variable("TARGET", fallback: "/work"),
        "KEPT": variable("KEPT"),
        "MALFORMED": variable("MALFORMED"),
      ])
  }

  @Test func listsVariablesInPreStartPortsWithoutWorkloadPortValidation() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        image: alpine
        pre_start:
          - ports: ["8080:0", "$PORT", {published: "$PUBLISHED"}]
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "PORT": variable("PORT"), "PUBLISHED": variable("PUBLISHED"),
      ])
  }

  @Test(arguments: [
    "services: [app]",
    "jobs: [task]",
    "services: {app: null}",
    "services: {app: alpine}",
    "jobs: {task: alpine}",
    "services: {app: {ports: [null]}}",
    "jobs: {task: {ports: [null]}}",
    "services: {app: {ports: null}}",
    "services: {app: {ports: [{published: 80}]}}",
    "services: {app: {build: [app]}}",
    "services: {app: {build: {ssh: null}}}",
    "services: {app: {build: {ssh: default}}}",
    "services: {app: {build: {ssh: false}}}",
    "services: {app: {volumes: [{type: bind, target: /data}]}}",
    "services: {app: {volumes: [{type: bind, source: '', target: /data}]}}",
    "services: {app: {develop: {watch: [{path: 42}]}}}",
    "services: {app: {logging: {driver: local}, pre_start: [{command: echo, logging: bad}]}}",
    "services: {app: {extends: null}}",
    "jobs: {task: {env_file: [{required: false}]}}",
    "services: {app: {volumes: [{source: data}]}}",
    "services: {app: {volumes: [':/data']}}",
    "services: {app: {volumes: [{type: bind, target: /data, bind: value}]}}",
    "services: {app: {configs: [123]}}",
    "services: {app: {devices: [123]}}",
    "services: {app: {gpus: 1}}",
    "services: {app: {ulimits: {nproc: [100, 100]}}}",
    "services: {app: {links: [null]}}",
    "services: {app: {networks: [null]}}",
    "services: {app: {depends_on: {db: null}}}",
    "services: {app: {volumes_from: [null]}}",
    "services: {app: {network_mode: 1}}",
    "networks: null",
    "volumes: {data: local}",
    "secrets: [key]",
    "configs: {value: [bad]}",
  ])
  func rejectsMalformedWorkloadsInVariablesMode(_ document: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try document.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"])
    #expect(result.status == 1)
    #expect(result.output.isEmpty)
  }

  @Test(arguments: [
    (#"volumes: [{type: bind, source: "$SOURCE", target: /data, bind: bad}]"#, []),
    (#"volumes: [{type: bind, source: "$SOURCE", target: /data, bind: bad}]"#, ["--no-normalize"]),
    (
      #"volumes: [{type: bind, source: "$SOURCE", target: /data, bind: bad}]"#,
      ["--no-path-resolution"]
    ),
    (#"volumes: [false, "$MOUNT"]"#, []),
    (#"configs: [42, "$CONFIG"]"#, []),
    (#"secrets: [42, "$SECRET"]"#, []),
    (#"devices: [42, "$DEVICE"]"#, []),
  ])
  func rejectsMalformedInitMountsWhenListingVariables(mounts: String, flags: [String]) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try "services: {app: {image: alpine, pre_start: [{\(mounts)}]}}".write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let result = try run(in: directory, ["--format=json"] + flags)
    #expect(result.status == 1)
    #expect(result.output.isEmpty)
  }

  @Test(arguments: [
    ("volumes: [{type: bind, target: /data}]", "--no-path-resolution"),
    ("develop: {watch: [{path: 42}]}", "--no-path-resolution"),
    ("logging: {driver: local}, pre_start: [{command: echo, logging: bad}]", "--no-normalize"),
  ])
  func skipsDisabledVariableTransforms(setting: String, flag: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try "services: {app: {image: '$IMAGE', \(setting)}}".write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json", flag])
    try #require(result.status == 0)
    #expect(try Value.parseJSON(result.output)["IMAGE"]["Name"] == "IMAGE")
  }

  @Test func listsUnresolvedValuesAfterCanonicalizingDeclarations() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try #"""
    services:
      app:
        labels: "build=${BUILD:-dev}"
        build:
          args: "TAG=${TAG:-latest}"
        networks: ["${NETWORK}"]
        depends_on: ["${BACKEND}"]
        volumes: ["${DATA}:/data"]
        env_file: ["${MISSING}"]
    volumes:
      data:
    """#.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--format=json"])
    try #require(result.status == 0)
    #expect(
      try Value.parseJSON(result.output) == [
        "BUILD": variable("BUILD", fallback: "dev"),
        "TAG": variable("TAG", fallback: "latest"),
        "DATA": variable("DATA"),
        "MISSING": variable("MISSING"),
      ])
  }

  @Test func skipsNormalizationButChecksResourceEntriesWhenListingVariables() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    let arguments = ["--no-normalize", "--format=json"]
    try "volumes: {data: local}".write(to: file, atomically: true, encoding: .utf8)
    #expect(try run(in: directory, arguments).status == 1)
    try "volumes: [data]".write(to: file, atomically: true, encoding: .utf8)
    #expect(try run(in: directory, arguments).status == 1)
    try "volumes: []".write(to: file, atomically: true, encoding: .utf8)
    #expect(try run(in: directory, arguments).status == 0)
  }

  @Test func permitsNullWorkloadsWhenNormalizationIsDisabled() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try "services: {app: null}".write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let result = try run(in: directory, ["--no-normalize", "--format=json"])
    try #require(result.status == 0)
    #expect(try Value.parseJSON(result.output) == [:])
  }

  private func variable(
    _ name: String, fallback: String = "", presence: String = "", required: Bool = false
  ) -> Value {
    [
      "Name": .string(name), "DefaultValue": .string(fallback),
      "PresenceValue": .string(presence), "Required": .bool(required),
    ]
  }

  private func run(in directory: URL, _ arguments: [String], variables: Bool = true) throws -> (
    status: Int32, output: String
  ) {
    let executable = try composeExecutable()
    let process = Process()
    process.executableURL = executable
    process.currentDirectoryURL = directory
    process.arguments = ["config"] + (variables ? ["--variables"] : []) + arguments
    process.environment = ["SHELL_VALUE": "synthetic-shell-value"]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let contents = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: contents, as: UTF8.self))
  }
}
