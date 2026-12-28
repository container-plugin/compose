import ContainerizationOCI
import CryptoKit
import Darwin
import Foundation

extension Engine {
  func imageHealthConfig(
    for record: ContainerRecord, check: (() throws -> Void)? = nil
  ) throws -> Value {
    let platform = record.raw["configuration"]["platform"]
    guard let os = platform["os"].string, let arch = platform["architecture"].string,
      let image = record.imageDigest
    else { return .null }
    do {
      let selected = Platform(arch: arch, os: os, variant: platform["variant"].string)
      return try StoredImageConfig(cli: cli, check: check).read(image: image, platform: selected)[
        "config"]
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw ComposeError("cannot read image healthcheck metadata for \(record.id)")
    }
  }
}

struct StoredImageConfig {
  let blobs: URL

  init(cli: AppleCLI, check: (() throws -> Void)? = nil) throws {
    blobs = try Self.storeRoot(cli: cli, check: check)
      .appendingPathComponent("content/blobs/sha256", isDirectory: true)
  }

  static func imageNames(cli: AppleCLI) throws -> Set<String> {
    let root = try storeRoot(cli: cli)
    guard let canonical = realpath(root.path, nil) else {
      throw ComposeError("cannot locate Apple's local image inventory")
    }
    defer { free(canonical) }
    let directory = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard directory >= 0 else {
      throw ComposeError("cannot open Apple's local image inventory directory")
    }
    defer { close(directory) }

    // Apple persists reference keys here even when image list omits unreadable roots.
    let fd = openat(directory, "state.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return [] }
    guard fd >= 0 else { throw ComposeError("cannot open Apple's local image inventory") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      let data = try file.readToEnd(),
      let records = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw ComposeError("invalid local image inventory from Apple container") }
    return Set(records.keys)
  }

  private static func storeRoot(cli: AppleCLI, check: (() throws -> Void)? = nil) throws -> URL {
    let arguments = ["system", "status", "--format", "json"]
    let status =
      if let check { try cli.supervisionJSON(arguments, check: check) } else {
        try cli.json(arguments)
      }
    guard let path = status["paths"]["appRoot"].string, path.hasPrefix("/") else {
      throw ComposeError("Apple container did not report its local data path")
    }
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  func read(image: String, platform: Platform? = nil) throws -> Value {
    // Apple re-encodes the image config for inspect, omitting Healthcheck, Shell and Volumes.
    let decoder = JSONDecoder()
    let root = try content(image)
    let manifest: Manifest
    if let index = try? decoder.decode(ContainerizationOCI.Index.self, from: root) {
      guard let platform, let variant = index.manifests.first(where: { $0.platform == platform })
      else {
        throw ComposeError("image platform is missing")
      }
      manifest = try decoder.decode(Manifest.self, from: content(variant.digest))
    } else {
      manifest = try decoder.decode(Manifest.self, from: root)
    }
    return try decoder.decode(Value.self, from: content(manifest.config.digest))
  }

  func buildManifest(image: String, platform: ImagePlatform) throws -> Descriptor {
    let index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: content(image))
    guard index.schemaVersion == 2, index.manifests.count == 1,
      let manifest = index.manifests.first, let actual = manifest.platform,
      [MediaTypes.imageManifest, MediaTypes.dockerManifest].contains(manifest.mediaType),
      manifest.size > 0, try ImagePlatform(actual.description) == platform
    else { throw ComposeError("expected a single build manifest for \(platform)") }
    return manifest
  }

  private func content(_ digest: String) throws -> Data {
    let expected = try ParsedDigest(parsing: digest)
    let data = try Data(contentsOf: expected.path(in: blobs), options: .mappedIfSafe)
    guard ParsedDigest(SHA256.hash(data: data)) == expected else {
      throw ComposeError("invalid image metadata blob")
    }
    return data
  }
}
