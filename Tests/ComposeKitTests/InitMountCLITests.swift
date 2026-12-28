import Foundation
import Testing

@testable import ComposeKit

struct InitMountCLITests {
  @Test(arguments: [[], ["--no-interpolate"]])
  func initCanClearInheritedCommandAndEntrypoint(_ flags: [String]) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          command: [serve]
          entrypoint: [/bin/service]
          pre_start:
            - command: null
              entrypoint: null
      """)
    let output = try fixture.succeed(["config", "--format=json"] + flags)
    let app = try Value.parseJSON(output)["services"]["app"]
    let initStep = try #require(app["pre_start"].array.first)
    #expect(app["command"] == ["serve"])
    #expect(app["entrypoint"] == ["/bin/service"])
    #expect(initStep.object["command"] == .null)
    #expect(initStep.object["entrypoint"] == .null)
  }

  @Test func configOmitsEmptyDeviceFieldsOnlyAfterDecodingTheModel() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          devices: [{source: '', target: /dev/bar}]
      """)
    let config = ["-p", "devicecase", "config"]
    let json = config + ["--format=json"]
    let resolved = try Value.parseJSON(fixture.succeed(json))
    #expect(resolved["services"]["app"]["devices"] == [["target": "/dev/bar"]])
    let raw = try Value.parseJSON(fixture.succeed(json + ["--no-interpolate"]))
    #expect(raw["services"]["app"]["devices"] == [["source": "", "target": "/dev/bar"]])
    #expect(
      try fixture.succeed(config + ["--hash=*"])
        == "app 0e0d7c7e315c593f5ce8c1ff34bafd735165ea061690a2e6d26e8f8519bca678\n")
    let preview = try fixture.invoke(["--dry-run", "up", "-d"])
    #expect(preview.status != 0)
    #expect(preview.error.contains("devices"))
  }

  @Test func configDistinguishesEmptyAndInvalidDeviceShorthand() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          pre_start:
            - devices: [':/dev/a', '/dev/b::', {source: /dev/c, target: '', permissions: ''}]
      jobs:
        task:
          image: alpine
          triggers: {manual: true}
          devices: ['::']
      """)
    let args = ["config", "--format=json"]
    let resolved = try Value.parseJSON(fixture.succeed(args))
    let step = try #require(resolved["services"]["app"]["pre_start"].array.first)
    #expect(
      step["devices"] == [
        ["target": "/dev/a", "permissions": "rwm"], ["source": "/dev/b", "target": "/dev/b"],
        ["source": "/dev/c"],
      ])
    #expect(resolved["jobs"]["task"]["devices"] == [[:]])
    let raw = try Value.parseJSON(fixture.succeed(args + ["--no-interpolate"]))
    let rawStep = try #require(raw["services"]["app"]["pre_start"].array.first)
    #expect(rawStep["devices"].array[1]["permissions"] == "")
    #expect(raw["jobs"]["task"]["devices"] == [["source": "", "target": "", "permissions": ""]])
  }

  @Test(arguments: [[], ["--no-normalize"]])
  func canonicalizesExtraDeviceFieldsBeforeListingVariables(_ flags: [String]) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          devices: ["$SOURCE:/guest:$PERMISSIONS:$EXTRA"]
        other:
          image: alpine
          pre_start: [{devices: ["$INIT:/guest:rw:extra"]}]
      jobs:
        task:
          image: alpine
          triggers: {manual: true}
          devices: ["$JOB:/guest:ro:extra"]
      """)
    let args = ["config", "--format=json"] + flags
    #expect(try fixture.invoke(args).status != 0)
    let raw = try Value.parseJSON(fixture.succeed(args + ["--no-interpolate"]))
    let step = try #require(raw["services"]["other"]["pre_start"].array.first)
    for container in [raw["services"]["app"], step, raw["jobs"]["task"]] {
      #expect(container["devices"] == [["source": "", "target": "", "permissions": "rwm"]])
    }
    #expect(try Value.parseJSON(fixture.succeed(args + ["--variables"])) == [:])
  }

  @Test(arguments: [false, true])
  func rendersMalformedInitVolumeShorthandOnlyInTheUninterpolatedModel(
    noNormalize: Bool
  ) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      services:
        app:
          image: alpine:3
          pre_start:
            - command: ['true']
              volumes: ['saved:', './src:/data:ro:extra', 'saved:/valid', '$CC_INITMOUNT_PATH']
      volumes: {saved: {}}
      """, in: directory)
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    let flags = ["--no-interpolate"] + (noNormalize ? ["--no-normalize"] : [])
    try #require(await Compose.run(args + flags) == 0)
    let model = try renderedModel(in: directory)
    let step = try #require(model["services"]["app"]["pre_start"].array.first)
    #expect(
      step["volumes"] == [
        "saved:", "./src:/data:ro:extra",
        ["type": "volume", "source": "saved", "target": "/valid", "volume": [:]],
        ["type": "volume", "target": "$CC_INITMOUNT_PATH", "volume": [:]],
      ])
  }

  @Test func normalizesEachInitAndJobConfigAndSecretInTheUninterpolatedModel() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      services:
        app:
          image: alpine:3
          pre_start:
            - command: ['true']
              configs: [{}, '$CC_INITMOUNT_CONFIG']
              secrets: [{source: ''}, '$CC_INITMOUNT_SECRET']
      jobs:
        task:
          image: alpine:3
          triggers: {manual: true}
          configs: [{}, '$CC_INITMOUNT_CONFIG']
          secrets: [{source: ''}, '$CC_INITMOUNT_SECRET']
      """, in: directory)
    try #require(await Compose.run(args + ["--no-interpolate"]) == 0)
    let model = try renderedModel(in: directory)
    let step = try #require(model["services"]["app"]["pre_start"].array.first)
    for container in [step, model["jobs"]["task"]] {
      #expect(container["configs"] == [[:], ["source": "$CC_INITMOUNT_CONFIG"]])
      #expect(
        container["secrets"] == [
          ["source": "", "target": "/run/secrets/"],
          ["source": "$CC_INITMOUNT_SECRET", "target": "/run/secrets/$CC_INITMOUNT_SECRET"],
        ])
    }
  }

  @Test(arguments: ["", ", target: null", ", target: 34"])
  func rejectsMissingOrNonStringJobVolumeTargetsWithUnresolvedOptions(
    _ targetEntry: String
  ) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      jobs:
        task:
          image: alpine:3
          triggers: {manual: true}
          volumes: [{type: volume, read_only: $CC_INITMOUNT_READ_ONLY\(targetEntry)}]
      """, in: directory)
    #expect(await Compose.run(args + ["--no-interpolate", "--quiet"]) == 1)
  }

  @Test(arguments: ["", ", target: null", ", target: 34"])
  func rejectsMissingOrNonStringJobDeviceTargets(_ targetEntry: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      jobs:
        task:
          image: alpine:3
          triggers: {manual: true}
          devices: [{source: '${CC_INITMOUNT_DEVICE:-/dev/null}'\(targetEntry)}]
      """, in: directory)
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    #expect(await Compose.run(args + ["--no-interpolate", "--quiet"]) == 1)
  }

  @Test(arguments: [false, true])
  func rendersLongDeviceTargetsAccordingToContainerRole(noInterpolate: Bool) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      services:
        app:
          image: alpine:3
          pre_start:
            - command: ['true']
              devices: [{source: /dev/null}]
      jobs:
        task:
          image: alpine:3
          triggers: {manual: true}
          devices: [{source: /dev/null, target: ''}, '/dev/zero']
      """, in: directory)
    try #require(await Compose.run(args + (noInterpolate ? ["--no-interpolate"] : [])) == 0)
    let model = try renderedModel(in: directory)
    let step = try #require(model["services"]["app"]["pre_start"].array.first)
    #expect(step["devices"] == [["source": "/dev/null"]])
    let longDevice: Value =
      noInterpolate ? ["source": "/dev/null", "target": ""] : ["source": "/dev/null"]
    #expect(
      model["jobs"]["task"]["devices"] == [
        longDevice, ["source": "/dev/zero", "target": "/dev/zero", "permissions": "rwm"],
      ])
  }

  @Test(arguments: ["", ", target: ''"])
  func checksDuplicateEmptyInitVolumeTargetsOnlyWithConsistency(_ targetEntry: String) async throws
  {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      services:
        app:
          image: alpine:3
          pre_start:
            - command: ['true']
              volumes: [{type: volume, source: saved}, {type: tmpfs\(targetEntry)}]
      volumes: {saved: {}}
      """, in: directory)
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    #expect(await Compose.run(args + ["--no-normalize", "--quiet"]) == 1)
    #expect(await Compose.run(args + ["--no-consistency", "--quiet"]) == 0)
    try #require(await Compose.run(args + ["--no-interpolate"]) == 0)
    let model = try renderedModel(in: directory)
    let step = try #require(model["services"]["app"]["pre_start"].array.first)
    let tmpfs: Value = targetEntry.isEmpty ? ["type": "tmpfs"] : ["type": "tmpfs", "target": ""]
    #expect(step["volumes"] == [["type": "volume", "source": "saved"], tmpfs])
  }

  @Test(arguments: [false, true])
  func rendersMissingInitAndJobFileMountSources(noInterpolate: Bool) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      x-files: &files
        configs: [{}, {source: '', target: /custom}]
        secrets: [{}, {source: ''}, {target: /custom}]
      services:
        app:
          image: alpine:3
          build: {context: ., dockerfile_inline: 'FROM scratch'}
          pre_start:
            - <<: *files
              command: ['true']
      jobs:
        task:
          <<: *files
          image: alpine:3
          triggers: {manual: true}
      """, in: directory)
    try #require(await Compose.run(args + (noInterpolate ? ["--no-interpolate"] : [])) == 0)
    let model = try renderedModel(in: directory)
    let step = try #require(model["services"]["app"]["pre_start"].array.first)
    let emptyConfig: Value =
      noInterpolate ? ["source": "", "target": "/custom"] : ["target": "/custom"]
    let emptySecret: Value =
      noInterpolate ? ["source": "", "target": "/run/secrets/"] : ["target": "/run/secrets/"]
    for container in [step, model["jobs"]["task"]] {
      #expect(container["configs"] == [[:], emptyConfig])
      #expect(
        container["secrets"] == [
          ["target": "/run/secrets/%!s(<nil>)"], emptySecret, ["target": "/custom"],
        ])
    }
    if !noInterpolate {
      let input = directory.appendingPathComponent("compose.yaml")
      #expect(await Compose.run(["-f", input.path, "build", "--print"]) == 0)
    }
  }

  @Test(arguments: ["configs", "secrets"], ["null", "34"])
  func rejectsExplicitNonStringJobFileMountSources(_ kind: String, _ source: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      jobs:
        task:
          image: alpine:3
          triggers: {manual: true}
          \(kind): [{source: \(source), target: '${CC_INITMOUNT_TARGET:-/custom}'}]
      """, in: directory)
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    #expect(await Compose.run(args + ["--no-interpolate", "--quiet"]) == 1)
  }

  @Test(arguments: ["configs", "secrets"])
  func onlyRendersMissingServiceFileMountSourcesWithoutConsistency(_ kind: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let args = try config(
      """
      services:
        app:
          image: alpine:3
          \(kind): [{}]
      """, in: directory)
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    #expect(await Compose.run(args + ["--no-consistency", "--quiet"]) == 0)
    #expect(await Compose.run(args + ["--no-interpolate", "--quiet"]) == 0)
  }

  @Test(arguments: [true, false], ["configs", "secrets"])
  func rejectsMissingFileMountSourcesWhenPreparingRuntime(isInit: Bool, _ kind: String)
    async throws
  {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let workload =
      isInit
      ? """
      services:
        app:
          image: alpine:3
          pre_start:
            - command: ['true']
              \(kind): [{}]
      """
      : """
      jobs:
        task:
          image: alpine:3
          triggers: {manual: true}
          \(kind): [{}]
      """
    _ = try config(workload, in: directory)
    let loader = ProjectLoader(
      options: Options(command: "up"), environment: [:], directory: directory)
    await #expect(throws: ComposeError.self) { try await loader.load() }
  }

  private func config(_ model: String, in directory: URL) throws -> [String] {
    let file = directory.appendingPathComponent("compose.yaml")
    try model.write(to: file, atomically: true, encoding: .utf8)
    let output = directory.appendingPathComponent("output.json")
    return [
      "-p", "initmounttests", "-f", file.path, "config", "--format", "json", "-o", output.path,
    ]
  }

  private func renderedModel(in directory: URL) throws -> Value {
    let output = directory.appendingPathComponent("output.json")
    return try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
  }
}
