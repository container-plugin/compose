import Testing

@testable import ComposeKit

struct WorkloadDevicesCLITests {
  @Test(arguments: [[], ["--no-interpolate"], ["--no-interpolate", "--no-normalize"]])
  func keepsLastCanonicalDeviceAtFirstTargetPosition(_ flags: [String]) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          devices: &devices [/dev/a, '/dev/a::$WIN', /dev/keep, '$LOSE:/dev/a:rw']
          pre_start:
            - devices: ['/dev/hook:/dev/a:r', '/dev/other:/dev/a:rw']
      jobs:
        task:
          image: alpine
          triggers: {manual: true}
          devices: *devices
      """)
    let args = ["config", "--format=json"]
    let environment = ["WIN": "rm", "LOSE": "/dev/other"]
    let output = try Value.parseJSON(fixture.succeed(args + flags, environment: environment))
    let permissions: Value = flags.contains("--no-interpolate") ? "$WIN" : "rm"
    let expected: [Value] = [
      ["source": "/dev/a", "target": "/dev/a", "permissions": permissions],
      ["source": "/dev/keep", "target": "/dev/keep", "permissions": "rwm"],
    ]
    #expect(output["services"]["app"]["devices"] == .array(expected))
    #expect(output["jobs"]["task"]["devices"] == .array(expected))

    let hook = try #require(output["services"]["app"]["pre_start"].array.first)
    let inherited = flags.contains("--no-normalize") ? [] : expected
    #expect(
      hook["devices"].array == inherited + [
        ["source": "/dev/hook", "target": "/dev/a", "permissions": "r"],
        ["source": "/dev/other", "target": "/dev/a", "permissions": "rw"],
      ])

    let variables = try Value.parseJSON(fixture.succeed(args + flags + ["--variables"]))
    #expect(Set(variables.object.keys) == ["WIN"])
  }

  @Test(arguments: [false, true])
  func expandsDefaultTargetsBetweenDocuments(_ separateFiles: Bool) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let base = """
      services:
        app:
          image: alpine
          devices: &base ['/dev/a::$FIRST', /dev/old]
      jobs:
        task:
          image: alpine
          triggers: {manual: true}
          devices: *base
      """
    let overlay = """
      services:
        app:
          devices: &overlay ['/dev/b::$SECOND', '$LATE:/dev/old:rw']
      jobs:
        task:
          devices: *overlay
      """
    var files = ["-f", "compose.yaml"]
    if separateFiles {
      try fixture.write("compose.yaml", base)
      try fixture.write("overlay.yaml", overlay)
      files += ["-f", "overlay.yaml"]
    } else {
      try fixture.write("compose.yaml", base + "\n---\n" + overlay)
    }
    let args = files + ["config", "--format=json"]
    let raw = try Value.parseJSON(fixture.succeed(args + ["--no-interpolate"]))
    let expected: Value = [
      ["source": "/dev/a", "target": "/dev/a", "permissions": "$FIRST"],
      ["source": "$LATE", "target": "/dev/old", "permissions": "rw"],
      ["source": "/dev/b", "target": "/dev/b", "permissions": "$SECOND"],
    ]
    #expect(raw["services"]["app"]["devices"] == expected)
    #expect(raw["jobs"]["task"]["devices"] == expected)
    let variables = try Value.parseJSON(fixture.succeed(args + ["--variables"]))
    #expect(Set(variables.object.keys) == ["FIRST", "SECOND", "LATE"])
  }

  @Test func extendsReplacesDevicesByTargetWithSingleLetterSources() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        base:
          image: alpine
          devices: ['x:/dev/a:rw', 'y:/dev/b:rw']
        app:
          extends: base
          devices: ['/dev/replacement:/dev/b:m']
      """)

    let output = try fixture.config([])
    #expect(
      output["services"]["app"]["devices"] == [
        ["source": "x", "target": "/dev/a", "permissions": "rw"],
        ["source": "/dev/replacement", "target": "/dev/b", "permissions": "m"],
      ])
    let hash = try fixture.succeed(["config", "--hash", "app"])
    #expect(hash == "app 7a5852949db39f2a9693c301511d54e571d0b824db8d3ad90a00ef9f43466f22\n")
  }

  @Test func previewStillRejectsEmptyDeviceSources() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          devices: [/dev/a, '/dev/a::rm', ':/dev/a']
      """)
    let output = try fixture.config([])
    #expect(
      output["services"]["app"]["devices"] == [
        ["source": "/dev/a", "target": "/dev/a", "permissions": "rm"]
      ])
    let preview = try fixture.invoke(["--dry-run", "up", "-d"])
    #expect(preview.status != 0)
    #expect(preview.error.contains("devices[0].source must be a nonempty string"))
  }
}
