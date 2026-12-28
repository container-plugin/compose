import Testing

@testable import ComposeKit

struct ConfigLimitsCLITests {
  @Test func configRendersAndHashesMergedServiceUlimits() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          ulimits:
            short_over_short: 100
            long_over_short: 100
            short_over_long: {soft: 100, hard: 200}
            long_over_long: {soft: 100, hard: 200}
      """)
    try fixture.write(
      "override.yaml",
      """
      services:
        app:
          ulimits:
            short_over_short: 500
            long_over_short: {soft: 500}
            short_over_long: 500
            long_over_long: {hard: 500}
      """)
    let args = ["-p", "sample", "-f", "compose.yaml", "-f", "override.yaml", "config"]
    let expected: Value = [
      "short_over_short": 500, "long_over_short": ["soft": 500],
      "short_over_long": 500, "long_over_long": ["soft": 100, "hard": 500],
    ]
    for flags in [[], ["--no-consistency"], ["--no-normalize"], ["--no-interpolate"]] {
      let json = try Value.parseJSON(fixture.succeed(args + flags + ["--format=json"]))
      #expect(json["services"]["app"]["ulimits"] == expected)
    }
    let yaml = try ComposeYAML.parse(fixture.succeed(args)).first
    #expect(yaml?["services"]["app"]["ulimits"]["long_over_short"] == ["soft": 500, "hard": 0])
    for flags in [[], ["--no-interpolate"]] {
      let hash = try fixture.succeed(args + flags + ["--hash=*"])
      #expect(hash == "app 4f316d063638c1546f94900b65ddadc30aad03a97025915155ef737828b164fc\n")
    }
  }

  @Test func configRetainsPartialBuildUlimitsAndRawValues() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          ulimits: {core: '0'}
          build:
            context: .
            ulimits: {core: 0, some_limit: 100, nofile: {soft: 100, hard: 200}}
      """)
    try fixture.write(
      "override.yaml",
      """
      services:
        app:
          build:
            ulimits: {some_limit: {soft: 500}, nofile: {hard: 500}}
      """)
    let files = ["-p", "sample", "-f", "compose.yaml", "-f", "override.yaml"]
    let args = files + ["config"]
    let json = try Value.parseJSON(fixture.succeed(args + ["--format=json"]))["services"]["app"]
    #expect(json["ulimits"]["core"] == [:])
    #expect(
      json["build"]["ulimits"] == [
        "core": [:], "some_limit": ["soft": 500], "nofile": ["soft": 100, "hard": 500],
      ])
    let yaml = try ComposeYAML.parse(fixture.succeed(args)).first?["services"]["app"]
    #expect(yaml?["build"]["ulimits"]["some_limit"] == ["soft": 500, "hard": 0])
    #expect(yaml?["ulimits"]["core"] == ["soft": 0, "hard": 0])
    let raw = try Value.parseJSON(
      fixture.succeed(args + ["--no-interpolate", "--format=json"]))["services"]["app"]
    #expect(raw["ulimits"]["core"] == "0")
    #expect(raw["build"]["ulimits"]["core"] == 0)
    #expect(raw["build"]["ulimits"]["some_limit"] == ["soft": 500])

    let hash = try fixture.invoke(args + ["--no-interpolate", "--hash=*"])
    #expect(hash.status != 0)
    #expect(hash.error.contains("ulimits.core"))

    let execution = try fixture.invoke(files + ["--dry-run", "build", "--builder", "test"])
    #expect(execution.status != 0)
    #expect(execution.error.contains("build.ulimits.some_limit.hard"))
  }

  @Test func unspecifiedReservationCountDefaultsOnlyWhenNeitherSelectorIsPresent() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          deploy:
            resources:
              reservations:
                devices:
                  - {capabilities: [gpu], driver: nvidia}
                  - {capabilities: [gpu], device_ids: [gpu0]}
                  - {capabilities: [gpu], device_ids: []}
                  - {capabilities: [gpu], count: 0}
      """)
    let args = ["-p", "sample", "config", "--format=json"]
    let path = ["services", "app", "deploy", "resources", "reservations", "devices"]
    let typed = try path.reduce(Value.parseJSON(fixture.succeed(args))) { $0[$1] }
    #expect(
      typed == [
        ["capabilities": ["gpu"], "driver": "nvidia", "count": -1],
        ["capabilities": ["gpu"], "device_ids": ["gpu0"]],
        ["capabilities": ["gpu"]], ["capabilities": ["gpu"]],
      ])
    for flags in [["--no-interpolate"], ["--no-interpolate", "--no-normalize"]] {
      let raw = try path.reduce(Value.parseJSON(fixture.succeed(args + flags))) { $0[$1] }
      #expect(
        raw == [
          ["capabilities": ["gpu"], "driver": "nvidia", "count": "all"],
          ["capabilities": ["gpu"], "device_ids": ["gpu0"]],
          ["capabilities": ["gpu"], "device_ids": []], ["capabilities": ["gpu"], "count": 0],
        ])
    }
    let expectedHash = "app 553b636f50bd5ec2d05ad050b9f10698bc6b51899bb5ff271b5f6c5cb17b8fed\n"
    for flags in [[], ["--no-interpolate"]] {
      let hash = try fixture.succeed(["-p", "sample", "config", "--hash=*"] + flags)
      #expect(hash == expectedHash)
    }
  }

  @Test(arguments: [
    "gpus: [{count: 0, device_ids: [], driver: '${DEVICE_DRIVER:-nvidia}'}]",
    "deploy: {resources: {reservations: {devices: [{capabilities: [gpu], count: 0, device_ids: [], driver: '${DEVICE_DRIVER:-nvidia}'}]}}}",
  ])
  func deviceRequestsRejectBothSelectorsEvenWithoutInterpolation(_ declaration: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          \(declaration)
      """)
    for flags in [
      ["--format=json"], ["--quiet", "--no-consistency"], ["--no-interpolate", "--no-normalize"],
      ["--hash=*"], ["--hash=*", "--no-interpolate"], ["--services", "--no-interpolate"],
    ] {
      let result = try fixture.invoke(["config"] + flags)
      #expect(result.status != 0)
      #expect(result.error.contains(#""count" and "device_ids" attributes are exclusive"#))
    }
    let variables = try Value.parseJSON(
      fixture.succeed(["config", "--variables", "--format=json"]))
    #expect(variables.object.keys.contains("DEVICE_DRIVER"))
  }
}
