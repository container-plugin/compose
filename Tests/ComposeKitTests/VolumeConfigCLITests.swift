import Foundation
import Testing

@testable import ComposeKit

struct VolumeConfigCLITests {
  @Test func laterFilesReplaceCanonicalShortTargetsInPlace() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: ['alpha:/data/.', 'alpha:/other']
        volumes: {alpha: {}, bravo: {}}
        """,
        """
        services:
          app:
            volumes: [{type: image, source: alpine:3.21, target: /data}]
        """,
        """
        services:
          app:
            volumes: ['bravo:/data/.:ro,nocopy', 'alpha:/extra']
        """,
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output)
    try #require(await Compose.run(args + ["--format=json", "--no-path-resolution"]) == 0)
    let mounts = try renderedMounts(output)
    #expect(mounts.map { $0["target"] } == ["/data", "/other", "/extra"])
    #expect(mounts.map { $0["source"] } == ["bravo", "alpha", "alpha"])
    #expect(mounts.first?["read_only"] == true)
    #expect(mounts.first?["volume"] == ["nocopy": true])
  }

  @Test func rejectsLongTargetsThatOnlyCollideAfterNormalization() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: [{type: bind, source: ./missing, target: /data/., bind: {create_host_path: false}}]
        """,
        """
        services:
          app:
            volumes: [{type: tmpfs, target: /data, tmpfs: {mode: '0750'}}]
        """,
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output)
    #expect(await Compose.run(["--dry-run"] + args + ["--quiet"]) == 1)
    try #require(
      await Compose.run(args + ["--format=json", "--no-path-resolution", "--no-normalize"]) == 0)
    let raw = try renderedMounts(output)
    #expect(raw.map { $0["target"] } == ["/data/.", "/data"])
    #expect(raw.first?["bind"] == ["create_host_path": false])
    try #require(await Compose.run(args + ["--format=json", "--no-consistency"]) == 0)
    #expect(try renderedMounts(output).map { $0["target"] } == ["/data", "/data"])
  }

  @Test func rejectsMalformedShortMountsWithAnEquivalentTarget() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: ["./invalid:/data/.:ro:extra", "./valid:/data"]
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    #expect(await Compose.run(arguments(files, output: output) + ["--quiet"]) == 1)
  }

  @Test func rendersEmptyLongOptionsAndPreservesExplicitBindOptOut() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes:
              - {type: bind, source: ./a, target: /a, bind: {propagation: ''}, consistency: ''}
              - {type: bind, source: ./b, target: /b, bind: {create_host_path: false}}
              - {type: bind, source: ./c, target: /c, bind: {create_host_path: true}}
              - {type: volume, source: alpha, target: /named, volume: {labels: {}, nocopy: false, subpath: ''}}
              - {type: image, source: alpine:3.21, target: /image, image: {subpath: ''}}
              - {type: tmpfs, target: /quoted, tmpfs: {mode: '0750'}}
              - {type: tmpfs, target: /number, tmpfs: {mode: 750}}
        volumes: {alpha: {}}
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output)
    try #require(await Compose.run(args + ["--format=json", "--no-path-resolution"]) == 0)
    let mounts = try renderedMounts(output)
    try #require(mounts.count == 7)
    #expect(mounts.map { $0["source"] }.prefix(3) == ["./a", "./b", "./c"])
    #expect(mounts.map { $0["bind"] }.prefix(3) == [[:], ["create_host_path": false], [:]])
    #expect(mounts[0]["consistency"].isNull)
    #expect(mounts[3]["volume"] == [:])
    #expect(mounts[4]["image"] == [:])
    #expect(mounts[5]["tmpfs"] == ["mode": 488])
    #expect(mounts[6]["tmpfs"] == ["mode": 750])
    try #require(await Compose.run(args + ["--format=json", "--no-interpolate"]) == 0)
    let raw = try renderedMounts(output)
    try #require(raw.count == 7)
    #expect(raw[3]["volume"] == ["labels": [:], "nocopy": false, "subpath": ""])
    #expect(raw[4]["image"] == ["subpath": ""])
  }

  @Test(arguments: ["+750", "-0"])
  func rejectsSignedStringTmpfsModes(_ mode: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: [{type: tmpfs, target: /data, tmpfs: {mode: '\(mode)'}}]
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output)
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    try #require(await Compose.run(args + ["--format=json", "--no-interpolate"]) == 0)
    let mounts = try renderedMounts(output)
    #expect(mounts.first?["tmpfs"]["mode"] == .string(mode))
  }

  @Test(arguments: [false, true])
  func rendersUninterpolatedMountFields(_ resolvePaths: Bool) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes:
              - {type: bind, source: ./src, target: /bind/., read_only: false}
              - {type: volume, source: named, target: '', read_only: false}
              - {type: bind, source: ./quoted, target: /quoted, read_only: 'false', bind: {create_host_path: 'false'}}
              - {type: bind, source: $SRC, target: $TARGET, read_only: $READ, bind: {create_host_path: $CREATE}}
              - {type: volume, source: named, target: /labels, volume: {labels: ['A=$KEY'], nocopy: $COPY}}
              - './src:${DEST:-/short}:ro'
        volumes: {named: {}}
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output) + ["--format=json", "--no-interpolate"]
    try #require(await Compose.run(args + (resolvePaths ? [] : ["--no-path-resolution"])) == 0)
    let mounts = try renderedMounts(output)
    try #require(mounts.count == 6)
    let resolvedDirectory = directory.resolvingSymlinksInPath()
    let source = resolvePaths ? resolvedDirectory.appendingPathComponent("src").path : "./src"
    let rawSource = resolvePaths ? resolvedDirectory.appendingPathComponent("$SRC").path : "$SRC"
    #expect(
      mounts[0] == [
        "type": "bind", "source": .string(source), "target": "/bind", "read_only": false,
      ])
    #expect(mounts[1] == ["type": "volume", "source": "named", "target": ".", "read_only": false])
    #expect(mounts[2]["read_only"] == "false")
    #expect(mounts[2]["bind"] == ["create_host_path": "false"])
    #expect(
      mounts[3] == [
        "type": "bind", "source": .string(rawSource), "target": "$TARGET",
        "read_only": "$READ", "bind": ["create_host_path": "$CREATE"],
      ])
    #expect(mounts[4]["volume"] == ["labels": ["A=$KEY"], "nocopy": "$COPY"])
    #expect(
      mounts[5] == [
        "type": "bind", "source": .string(source), "target": "${DEST:-/short}", "read_only": true,
        "bind": ["create_host_path": true],
      ])
  }

  @Test(arguments: ["", ", target: null", ", target: 34"])
  func rejectsMissingOrNonStringUninterpolatedTargets(_ targetEntry: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: [{type: volume, read_only: $READ\(targetEntry)}]
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output) + ["--no-interpolate", "--quiet"]
    #expect(await Compose.run(args) == 1)
    #expect(await Compose.run(args + ["--no-path-resolution"]) == 1)
  }

  @Test(arguments: ["", ", source: ''"])
  func requiresUninterpolatedBindSourceWhenResolvingPaths(_ sourceEntry: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: [{type: bind, target: /bind, read_only: $READ\(sourceEntry)}]
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output) + ["--no-interpolate"]
    #expect(await Compose.run(args + ["--quiet"]) == 1)
    try #require(await Compose.run(args + ["--format=json", "--no-path-resolution"]) == 0)
    let mount = try #require(try renderedMounts(output).first)
    #expect(mount["target"] == "/bind")
    #expect(mount["read_only"] == "$READ")
    #expect(mount["source"] == (sourceEntry.isEmpty ? .null : ""))
  }

  @Test(arguments: ["./src::ro", "./src:/data:ro:extra", "${SOURCE:/target:ro"])
  func rejectsMalformedShortMountsBesideUninterpolatedMounts(_ mount: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = try writeDocuments(
      [
        """
        services:
          app:
            image: alpine:3.21
            volumes: ['\(mount)', '$MOUNT']
        """
      ], in: directory)
    let output = directory.appendingPathComponent("output")
    let args = arguments(files, output: output) + ["--no-interpolate", "--quiet"]
    #expect(await Compose.run(args) == 1)
  }

  private func writeDocuments(_ documents: [String], in directory: URL) throws -> [URL] {
    try documents.enumerated().map { index, document in
      let file = directory.appendingPathComponent("compose-\(index).yaml")
      try document.write(to: file, atomically: true, encoding: .utf8)
      return file
    }
  }

  private func arguments(_ files: [URL], output: URL) -> [String] {
    ["-p", "cc17-volumes"] + files.flatMap { ["-f", $0.path] } + ["config", "-o", output.path]
  }

  private func renderedMounts(_ output: URL) throws -> [Value] {
    let data = try String(contentsOf: output, encoding: .utf8)
    return try Value.parseJSON(data)["services"]["app"]["volumes"].array
  }
}
