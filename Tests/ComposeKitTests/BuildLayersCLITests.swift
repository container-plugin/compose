import Foundation
import Testing

@testable import ComposeKit

struct BuildLayersCLITests {
  private func physicalPath(_ directory: URL) throws -> String {
    let path = try #require(realpath(directory.path, nil))
    defer { free(path) }
    return String(cString: path)
  }

  @Test(arguments: [false, true])
  func mergesSSHMappingOverCanonicalList(_ externalExtends: Bool) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let base = """
      services:
        app:
          build:
            ssh: [default, signing=./old, inherited=./kept]
      """
    let overlay = """
      services:
        app:
          \(externalExtends ? "extends: {file: component/base.yaml, service: app}" : "")
          build:
            ssh: {signing: ./new, other: ./other}
      """
    if externalExtends {
      try fixture.write("component/base.yaml", base)
      try fixture.write("compose.yaml", overlay)
    } else {
      try fixture.write("compose.yaml", base + "\n---\n" + overlay)
    }
    let build = try fixture.config([])["services"]["app"]["build"]
    let root = try physicalPath(fixture.directory)
    let inherited = externalExtends ? "/component/kept" : "/kept"
    #expect(
      build["ssh"].strings == [
        "default", "inherited=\(root)\(inherited)", "other=\(root)/other", "signing=\(root)/new",
      ])
  }

  @Test(arguments: [false, true])
  func requiresOverrideForASecondSSHList(_ externalExtends: Bool) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let base = "services: {app: {build: {ssh: [default]}}}"
    let reference = externalExtends ? "extends: {file: component/base.yaml, service: app}, " : ""
    let overlay = "services: {app: {\(reference)build: {ssh: "
    if externalExtends {
      try fixture.write("component/base.yaml", base)
    }
    let prefix = externalExtends ? "" : base + "\n---\n"
    try fixture.write("compose.yaml", prefix + overlay + "[signing=./key]}}}")
    let rejected = try fixture.invoke(["config", "--format=json"])
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("build.ssh"))

    try fixture.write("compose.yaml", prefix + overlay + "!override [signing=./key]}}}")
    let build = try fixture.config([])["services"]["app"]["build"]
    let root = try physicalPath(fixture.directory)
    #expect(build["ssh"].strings == ["signing=\(root)/key"])
  }

  @Test func rejectsBareInheritedContextAndPreservesUninterpolatedList() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml", "services: {app: {extends: {file: component/base.yaml, service: app}}}")
    try fixture.write(
      "component/base.yaml", "services: {app: {build: {additional_contexts: [valid=./data, BARE]}}}"
    )
    let rejected = try fixture.invoke(["config", "--format=json"])
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("additional_contexts"))
    let raw = try fixture.succeed([
      "config", "--format=json", "--no-interpolate", "--no-path-resolution",
    ])
    let contexts = try Value.parseJSON(raw)["services"]["app"]["build"]["additional_contexts"]
    #expect(contexts == ["component/valid=./data", "component/BARE"])
  }

  @Test func mergesBuildScalarValuesWithoutChangingQuotedArguments() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          build:
            args: {NUMBER: 1.0, LITERAL: '1.0'}
            additional_contexts: {number: 1.0}
      ---
      services:
        app:
          build:
            args: {SECOND: 2.0}
            additional_contexts: {other: 2.0}
      """)
    let build = try fixture.config([])["services"]["app"]["build"]
    let root = try physicalPath(fixture.directory)
    #expect(build["args"] == ["NUMBER": "1", "LITERAL": "1.0", "SECOND": "2"])
    #expect(
      build["additional_contexts"] == [
        "number": .string(root + "/1"), "other": .string(root + "/2"),
      ])
    let raw = try fixture.succeed([
      "config", "--format=json", "--no-interpolate", "--no-path-resolution",
    ])
    let model = try Value.parseJSON(raw)["services"]["app"]["build"]
    #expect(model["args"] == ["LITERAL=1.0", "NUMBER=1", "SECOND=2"])
    #expect(model["additional_contexts"] == ["number": "1", "other": "2"])
  }

  @Test func keepsBaseSequenceEntriesAndMergesCanonicalBuildSecrets() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          build:
            cache_from: [example.test/cache, example.test/cache]
            cache_to: [type=inline, type=inline]
            platforms: [linux/arm64, linux/arm64]
            secrets: [token]
      secrets: {token: {file: ./token}}
      ---
      services:
        app:
          build:
            cache_from: [example.test/cache, example.test/fallback]
            cache_to: [type=inline, example.test/export]
            platforms: [linux/arm64, linux/amd64]
            secrets: [{source: token}, {source: token, target: alternate}]
      """)
    let build = try fixture.config([])["services"]["app"]["build"]
    #expect(
      build["cache_from"] == [
        "example.test/cache", "example.test/cache", "example.test/fallback",
      ])
    #expect(build["cache_to"] == ["type=inline", "type=inline", "example.test/export"])
    #expect(build["platforms"] == ["linux/arm64", "linux/arm64", "linux/amd64"])
    #expect(build["secrets"] == [["source": "token"], ["source": "token", "target": "alternate"]])
  }
}
