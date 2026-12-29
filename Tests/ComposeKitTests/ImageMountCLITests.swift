import ContainerizationArchive
import ContainerizationOCI
import Foundation
import Testing
import libzstd

@testable import ComposeKit

struct ImageMountCLITests {
  @Test func seedsOnlyEmptyNamedBindVolumesAndLeavesExistingEntriesAlone() throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let files = FileManager.default
    let base = fixture.directory.appendingPathComponent("backing")
    let child = base.appendingPathComponent("selected")
    try files.createDirectory(at: child, withIntermediateDirectories: true)
    let model = """
      name: imagecheck
      services:
        app:
          image: app:local
          network_mode: none
          volumes:
            - {type: volume, source: saved, target: /assets, read_only: true, volume: {subpath: selected}}
            - ./plain:/data
      volumes:
        saved:
          driver_opts: {type: none, o: bind, device: ./backing}
      """
    let create = ["create", "--pull", "never", "--force-recreate"]
    for (source, options) in [
      (model, ["--dry-run"] + create),
      (
        model.replacingOccurrences(
          of: "subpath: selected", with: "subpath: selected, nocopy: true"), create
      ),
    ] {
      let result = try fixture.invoke(project: source, options)
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(try files.contentsOfDirectory(atPath: child.path).isEmpty)
    }
    let marker = child.appendingPathComponent(".preserve")
    try files.createSymbolicLink(atPath: marker.path, withDestinationPath: "../missing")
    let preserved = try fixture.invoke(project: model, create)
    try #require(preserved.status == 0, Comment(rawValue: preserved.error))
    #expect(try files.contentsOfDirectory(atPath: child.path) == [".preserve"])
    try files.removeItem(at: marker)
    try files.removeItem(at: fixture.directory.appendingPathComponent("image.tar"))
    let result = try fixture.invoke(project: model, create)
    try #require(result.status == 0, Comment(rawValue: result.error))
    let release = child.appendingPathComponent("release")
    #expect(try String(contentsOf: release, encoding: .utf8) == "final")
    #expect(
      try String(contentsOf: child.appendingPathComponent("alias"), encoding: .utf8)
        == "linked from outside selection")
    #expect(
      try files.destinationOfSymbolicLink(atPath: child.appendingPathComponent("outside").path)
        == "/guest-only")
    #expect(!files.fileExists(atPath: child.appendingPathComponent("removed").path))
    #expect(try files.contentsOfDirectory(atPath: base.path) == ["selected"])
    try "custom".write(to: release, atomically: true, encoding: .utf8)
    let again = try fixture.invoke(project: model, create)
    try #require(again.status == 0, Comment(rawValue: again.error))
    #expect(try String(contentsOf: release, encoding: .utf8) == "custom")
  }

  @Test func stagesOnlyTheSelectedImageDataAndRemovesItOnDown() throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke("assets", ["up", "--no-start", "--pull", "never"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let stage = try fixture.stagedMount()
    #expect(
      try String(contentsOf: stage.appendingPathComponent("release"), encoding: .utf8) == "final")
    #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent("removed").path))
    #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent("ignored").path))
    #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent("original").path))
    #expect(
      try String(contentsOf: stage.appendingPathComponent("alias"), encoding: .utf8)
        == "linked from outside selection")
    #expect(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: stage.appendingPathComponent("outside").path) == "/guest-only")
    let same = try fixture.invoke("assets", ["up", "--no-start", "--pull", "never"])
    try #require(same.status == 0, Comment(rawValue: same.error))
    #expect(try fixture.actions() == ["create"])
    try fixture.archive(release: "retagged", revision: "updated")
    let updated = try fixture.invoke("assets", ["up", "--no-start", "--pull", "never"])
    try #require(updated.status == 0, Comment(rawValue: updated.error))
    #expect(
      try String(contentsOf: stage.appendingPathComponent("release"), encoding: .utf8) == "retagged"
    )
    #expect(try fixture.actions() == ["create", "delete", "create"])
    let archive = fixture.directory.appendingPathComponent("image.tar")
    let oldArchive = try Data(contentsOf: archive)
    try fixture.archive(release: "newer", revision: "future")
    let nextArchive = try Data(contentsOf: archive)
    try FileManager.default.removeItem(at: fixture.cachedManifest())
    try oldArchive.write(to: archive)
    let inconsistent = try fixture.invoke("assets", ["up", "--no-start", "--pull", "never"])
    #expect(inconsistent.status != 0)
    #expect(inconsistent.error.contains("changed during staging"))
    #expect(
      try String(contentsOf: stage.appendingPathComponent("release"), encoding: .utf8) == "retagged"
    )
    #expect(try fixture.actions() == ["create", "delete", "create"])
    try nextArchive.write(to: archive)
    let rejected = try fixture.invoke("assets/missing", ["up", "--no-start", "--pull", "never"])
    #expect(rejected.status != 0)
    #expect(try fixture.actions() == ["create", "delete", "create"])
    let down = try fixture.invoke("assets", ["down"])
    try #require(down.status == 0, Comment(rawValue: down.error))
    #expect(!FileManager.default.fileExists(atPath: stage.path))
  }

  @Test func mountsAnOfflineImageWithoutExportingIt() throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("image.tar"))
    let result = try fixture.invoke("assets/release", ["up", "--no-start", "--pull", "never"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(try String(contentsOf: fixture.stagedMount(), encoding: .utf8) == "final")
  }

  @Test(
    arguments: [false, true],
    [
      ("application/vnd.oci.image.layer.nondistributable.v1.tar+gzip", Filter.gzip),
      ("application/vnd.oci.image.layer.nondistributable.v1.tar+zstd", Filter.zstd),
      ("application/vnd.docker.image.rootfs.foreign.diff.tar", Filter.none),
      ("application/vnd.docker.image.rootfs.foreign.diff.tar.gzip", Filter.gzip),
    ]
  )
  func mountsRestrictedLayers(export: Bool, upperLayer: (mediaType: String, filter: Filter))
    throws
  {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    try fixture.archive(restrictedUpperLayer: upperLayer)
    if export {
      try FileManager.default.removeItem(at: fixture.cachedManifest())
    } else {
      try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("image.tar"))
    }
    let result = try fixture.invoke("assets", ["up", "--no-start", "--pull", "never"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let stage = try fixture.stagedMount()
    #expect(
      try String(contentsOf: stage.appendingPathComponent("release"), encoding: .utf8) == "final")
    #expect(
      try String(contentsOf: stage.appendingPathComponent("alias"), encoding: .utf8)
        == "linked from outside selection")
    #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent("removed").path))
  }

  @Test func upRefreshesAnImageMountAfterPullingItsTag() throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let original = try fixture.invoke("assets/release", ["up", "--no-start", "--pull", "missing"])
    try #require(original.status == 0, Comment(rawValue: original.error))
    let stage = try fixture.stagedMount()
    #expect(try String(contentsOf: stage, encoding: .utf8) == "final")
    #expect(try fixture.actions() == ["create"])

    try fixture.archive(release: "pulled", revision: "new", nextPull: true)
    let refreshed = try fixture.invoke("assets/release", ["up", "--no-start", "--pull", "always"])
    try #require(refreshed.status == 0, Comment(rawValue: refreshed.error))
    #expect(
      try fixture.actions() == ["create", "pull app:local", "pull data:local", "delete", "create"])
    #expect(try String(contentsOf: stage, encoding: .utf8) == "pulled")

    let stable = try fixture.invoke("assets/release", ["up", "--no-start", "--pull", "missing"])
    try #require(stable.status == 0, Comment(rawValue: stable.error))
    #expect(
      try fixture.actions() == ["create", "pull app:local", "pull data:local", "delete", "create"])
  }

  @Test func exportsWhenTheSelectedManifestIsMissingFromTheCache() throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    try fixture.archive(release: "exported", revision: "export")
    try FileManager.default.removeItem(at: fixture.cachedManifest())
    let result = try fixture.invoke("assets/release", ["up", "--no-start", "--pull", "never"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(try String(contentsOf: fixture.stagedMount(), encoding: .utf8) == "exported")
  }

  @Test(arguments: [false, true])
  func rejectsAnUnverifiedCachedLayerBeforeReplacingTheContainer(symlink: Bool) throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let options = ["up", "--no-start", "--pull", "never"]
    let original = try fixture.invoke("assets/release", options)
    try #require(original.status == 0, Comment(rawValue: original.error))
    let stage = try fixture.stagedMount()
    try fixture.archive(release: "changed", revision: "bad")
    let manager = FileManager.default
    let layer = try fixture.cachedLayer()
    if symlink {
      let outside = fixture.directory.appendingPathComponent("outside-store")
      try manager.moveItem(at: layer, to: outside)
      try manager.createSymbolicLink(at: layer, withDestinationURL: outside)
    } else {
      try Data(repeating: 0, count: Data(contentsOf: layer).count).write(to: layer)
    }
    let result = try fixture.invoke("assets/release", options)
    #expect(result.status != 0)
    #expect(result.error.contains("cached image content"))
    #expect(try fixture.actions() == ["create"])
    #expect(try String(contentsOf: stage, encoding: .utf8) == "final")
  }

  @Test func rejectsARetagDuringCacheStaging() throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let options = ["up", "--no-start", "--pull", "never"]
    let original = try fixture.invoke("assets/release", options)
    try #require(original.status == 0, Comment(rawValue: original.error))
    let stage = try fixture.stagedMount()
    let oldManifest = try Data(contentsOf: fixture.directory.appendingPathComponent("manifest"))
    try fixture.archive(release: "changed", revision: "new")
    try oldManifest.write(to: fixture.directory.appendingPathComponent("retag-after-inspect"))
    let result = try fixture.invoke("assets/release", options)
    #expect(result.status != 0)
    #expect(result.error.contains("changed during staging"))
    #expect(try fixture.actions() == ["create"])
    #expect(try String(contentsOf: stage, encoding: .utf8) == "final")
  }

  @Test(arguments: [
    "content/release", "assets/selector", "assets/../content/release",
    "assets/alias",
  ])
  func resolvesImageSubpathsThroughLinks(subpath: String) throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(subpath, ["up", "--no-start", "--pull", "never"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let stage = try fixture.stagedMount()
    let expected = subpath == "assets/alias" ? "linked from outside selection" : "final"
    #expect(try String(contentsOf: stage, encoding: .utf8) == expected)
    let down = try fixture.invoke(subpath, ["down"])
    try #require(down.status == 0, Comment(rawValue: down.error))
    #expect(!FileManager.default.fileExists(atPath: stage.path))
  }

  @Test(arguments: [
    "../escape", "/absolute", "assets/outside", "assets/escape",
    "assets/cycle", "assets/missing", "assets/release/child",
  ])
  func rejectsUnsafeAndMissingSubpaths(subpath: String) throws {
    let fixture = try ImageMountFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(subpath, ["up", "--no-start", "--pull", "never"])
    #expect(result.status != 0)
    #expect(result.error.contains("volumes.image.subpath"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("arguments").path))
  }
}

private struct ImageMountFixture {
  let directory: URL
  let binary: URL

  init() throws {
    binary = try composeExecutable()
    let files = FileManager.default
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    let executable = directory.appendingPathComponent("container")
    try Self.stub.write(to: executable, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try archive()
    try files.copyItem(
      at: directory.appendingPathComponent("manifest"),
      to: directory.appendingPathComponent("app-manifest"))
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func invoke(_ subpath: String, _ args: [String]) throws -> (status: Int32, error: String) {
    let yaml = """
      name: imagecheck
      services:
        app:
          image: app:local
          network_mode: none
          volumes:
            - {type: image, source: data:local, target: /data, image: {subpath: '\(subpath)'}}
      """
    return try invoke(project: yaml, args)
  }

  func invoke(project yaml: String, _ args: [String]) throws -> (status: Int32, error: String) {
    try yaml.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let child = Process()
    child.executableURL = binary
    child.currentDirectoryURL = directory
    child.arguments = args
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    let stderr = Pipe()
    child.standardError = stderr
    try child.run()
    let data = stderr.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (child.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  func stagedMount() throws -> URL {
    let data = try Data(contentsOf: directory.appendingPathComponent("arguments"))
    let args = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    let suffix = ":/data:ro,nosuid,nodev,noexec"
    let argument = try #require(args.first { $0.hasSuffix(suffix) })
    return URL(fileURLWithPath: String(argument.dropLast(suffix.count)))
  }

  func actions() throws -> [String] {
    try String(contentsOf: directory.appendingPathComponent("actions"), encoding: .utf8)
      .split(separator: "\n").map(String.init)
  }

  func cachedManifest() throws -> URL {
    let digest = try String(
      contentsOf: directory.appendingPathComponent("manifest"), encoding: .utf8)
    return try cachedBlob(digest)
  }

  func cachedLayer() throws -> URL {
    let manifest: Manifest = try LocalContent(path: cachedManifest()).decode()
    return try cachedBlob(#require(manifest.layers.last).digest)
  }

  private func cachedBlob(_ digest: String) throws -> URL {
    let hash = try ParsedDigest(parsing: digest)
    return directory.appendingPathComponent("content/blobs/sha256")
      .appendingPathComponent(hash.encoded)
  }

  func archive(
    release: String = "final", revision: String = "source", nextPull: Bool = false,
    restrictedUpperLayer: (mediaType: String, filter: Filter)? = nil
  ) throws {
    let base = try layer(
      "base.tar",
      [
        ("assets", nil), ("assets/removed", "lower"), ("ignored", "outside selection"),
        ("original", "linked from outside selection"),
      ],
      mediaType: restrictedUpperLayer != nil
        ? "application/vnd.oci.image.layer.nondistributable.v1.tar" : MediaTypes.imageLayer)
    let upper = try layer(
      "upper.tar", [("assets/.wh.removed", ""), ("assets/release", release)],
      mediaType: restrictedUpperLayer?.mediaType ?? MediaTypes.imageLayer,
      filter: restrictedUpperLayer?.filter ?? .none,
      withLink: true)
    let configuration = OCIBlob(
      Data(#"{"config":{"Volumes":{"/data":{}}}}"#.utf8), type: MediaTypes.imageConfig)
    let manifest = try OCIBlob(
      Manifest(config: configuration.descriptor, layers: [base.descriptor, upper.descriptor]),
      type: MediaTypes.imageManifest)
    let index = try OCIBlob(
      ContainerizationOCI.Index(manifests: [manifest.descriptor]), type: MediaTypes.index)
    let prefix = nextPull ? "next-" : ""
    let url = directory.appendingPathComponent(prefix + "image.tar")
    let writer = try ArchiveWriter(format: .pax, filter: .none, file: url)
    try Self.append("index.json", data: index.bytes, to: writer)
    let store = directory.appendingPathComponent("content/blobs/sha256")
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    for blob in [base, upper, configuration, manifest] {
      let hash = blob.descriptor.digest.dropFirst("sha256:".count)
      try blob.bytes.write(to: store.appendingPathComponent(String(hash)))
      try Self.append("blobs/sha256/\(hash)", data: blob.bytes, to: writer)
    }
    try writer.finishEncoding()
    try revision.write(
      to: directory.appendingPathComponent(prefix + "revision"), atomically: true, encoding: .utf8)
    try manifest.descriptor.digest.write(
      to: directory.appendingPathComponent(prefix + "manifest"), atomically: true, encoding: .utf8)
  }

  private func layer(
    _ name: String, _ contents: [(String, String?)], mediaType: String, filter: Filter = .none,
    withLink: Bool = false
  ) throws -> OCIBlob {
    let url = directory.appendingPathComponent(name)
    let writer = try ArchiveWriter(
      format: .pax, filter: filter == .zstd ? .none : filter, file: url)
    for (path, value) in contents {
      try Self.append(path, data: value.map { Data($0.utf8) }, to: writer)
    }
    if withLink {
      let links = [
        ("assets/outside", "/guest-only"), ("content", "assets"),
        ("assets/selector", "../content/release"), ("assets/escape", "../../ignored"),
        ("assets/cycle", "cycle"),
      ]
      for (path, target) in links {
        let link = WriteEntry()
        link.path = path
        link.fileType = .symbolicLink
        link.symlinkTarget = target
        link.permissions = 0o777
        try writer.writeEntry(entry: link, data: nil)
      }
      let alias = WriteEntry()
      alias.path = "assets/alias"
      alias.hardlink = "original"
      alias.permissions = 0o644
      try writer.writeEntry(entry: alias, data: nil)
    }
    try writer.finishEncoding()
    let bytes = try Data(contentsOf: url)
    return OCIBlob(filter == .zstd ? try zstd(bytes) : bytes, type: mediaType)
  }

  private func zstd(_ input: Data) throws -> Data {
    var compressed = Data(count: ZSTD_compressBound(input.count))
    let size = compressed.withUnsafeMutableBytes { destination in
      input.withUnsafeBytes { source in
        ZSTD_compress(
          destination.baseAddress, destination.count, source.baseAddress, source.count, 1)
      }
    }
    try #require(ZSTD_isError(size) == 0)
    compressed.count = size
    return compressed
  }

  private static func append(_ path: String, data: Data?, to writer: ArchiveWriter) throws {
    let entry = WriteEntry()
    entry.path = path
    entry.fileType = data == nil ? .directory : .regular
    entry.permissions = data == nil ? 0o755 : 0o644
    entry.size = Int64(data?.count ?? 0)
    if let data {
      try writer.writeEntry(entry: entry, data: data)
    } else {
      try writer.writeEntry(entry: entry, data: nil)
    }
  }

  private static let stub = #"""
    #!/bin/sh
    set -eu
    case "$1" in
      system) [ "$2" = status ]; printf '{"paths":{"appRoot":"%s"}}\n' "$(pwd -P)" ;;
      list)
        if [ -f record ]; then cat record; else printf '[]\n'; fi
        ;;
      network|volume) [ "$2" = list ]; printf '[]\n' ;;
      image)
        case "$2" in
          inspect)
            case "$3" in
              app:local) digest=app; manifest=$(cat app-manifest) ;;
              data:local)
                digest=$(cat revision); manifest=$(cat manifest)
                if [ -f retag-after-inspect ]; then mv retag-after-inspect manifest; fi
                ;;
              *) exit 92 ;;
            esac
            printf '[{"configuration":{"descriptor":{"digest":"sha256:%s"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"},"digest":"%s"}]}]\n' "$digest" "$manifest"
            ;;
          save)
            [ "$3" = --output ] && [ "$5" = --platform ] && [ "$6" = linux/arm64 ]
            { [ "$7" = data:local ] || [ "$7" = app:local ]; } && cp image.tar "$4"
            ;;
          pull)
            for source do :; done
            printf 'pull %s\n' "$source" >> actions
            case "$source" in
              app:local) ;;
              data:local)
                for file in revision manifest image.tar; do
                  mv "next-$file" "$file"
                done
                ;;
              *) exit 93 ;;
            esac
            ;;
          *) exit 91 ;;
        esac
        ;;
      create)
        printf 'create\n' >> actions
        printf '%s\0' "$@" > arguments
        labels="" sep=""
        while [ "$#" -gt 1 ]; do
          if [ "$1" = --label ]; then
            labels="$labels$sep\"${2%%=*}\":\"${2#*=}\""
            sep=,
            shift
          fi
          shift
        done
        printf '[{"id":"imagecheck-app-1","configuration":{"labels":{%s},"image":{"descriptor":{"digest":"sha256:app"}}},"status":{"state":"stopped"}}]\n' "$labels" > record
        ;;
      delete) printf 'delete\n' >> actions; rm record ;;
      *) exit 90 ;;
    esac
    """#
}
