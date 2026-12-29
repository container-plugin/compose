import ContainerizationArchive
import ContainerizationEXT4
import ContainerizationOCI
import Darwin
import Foundation
import Synchronization

struct ImageMount {
  static let digestLabel = "com.docker.compose.image-mounts"

  enum Source {
    case image(ImageTarget, subpath: [String])
    case snapshot(ImageMountSnapshot)
  }

  let source: Source
  let location: URL

  init(image: ImageTarget, subpath: String, location: URL) throws {
    guard !subpath.hasPrefix("/"), let components = ImageMountTree.path(subpath) else {
      throw ComposeError("volumes.image.subpath must stay inside the source image")
    }
    source = .image(image, subpath: components)
    self.location = location
  }

  init(source: Source, location: URL) {
    self.source = source
    self.location = location
  }

  static func location(in directory: URL, target: String) -> URL {
    stagedMountLocation(in: directory, key: digest("image/" + target))
  }

  func fingerprint(_ images: [ImageTarget: String]) -> String? {
    switch source {
    case .image(let image, let subpath):
      guard let version = images[image] else { return nil }
      return digest(
        [image.description, version, subpath.joined(separator: "/")].joined(separator: "\0"))
    case .snapshot(let snapshot):
      return snapshot.fingerprint
    }
  }

  static func archive(
    _ image: ImageTarget, in engine: Engine, directory: URL, expectedDigest: String
  ) throws -> URL {
    let manager = FileManager.default
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

    let layers = try Self.verifiedLayers(
      image, in: engine, directory: directory, expectedDigest: expectedDigest)
    return try Self.merge(layers, directory: directory)
  }

  private static func verifiedLayers(
    _ image: ImageTarget, in engine: Engine, directory: URL, expectedDigest: String
  ) throws -> [(URL, Filter)] {
    let digest = try ParsedDigest(parsing: expectedDigest)
    do {
      let cache = try ImageBlobCache(cli: engine.cli, staging: directory)
      let manifest: Manifest = try cache.content(digest).decode()
      let layers = try Self.layers(manifest) {
        try cache.content(ParsedDigest(parsing: $0.digest), size: $0.size)
      }
      guard try engine.localManifest(image) == expectedDigest else {
        throw ComposeError("image mount source \(image) changed during staging")
      }
      return layers
    } catch is ImageBlobCache.Unavailable {
      let layout = try OCIImageLayout(image, directory: directory, cli: engine.cli)
      let manifest = try Self.exportedManifest(layout, expectedDigest: expectedDigest, image: image)
      return try Self.layers(manifest, content: layout.content)
    }
  }

  private static func exportedManifest(
    _ layout: OCIImageLayout, expectedDigest: String, image: ImageTarget
  ) throws -> Manifest {
    var descriptor = layout.image
    for _ in 0..<16 {
      if [MediaTypes.imageManifest, MediaTypes.dockerManifest].contains(descriptor.mediaType) {
        break
      }
      guard [MediaTypes.index, MediaTypes.dockerManifestList].contains(descriptor.mediaType) else {
        throw ComposeError("expected an image manifest for an image mount")
      }
      let index: ContainerizationOCI.Index = try layout.content(descriptor).decode()
      guard index.manifests.count == 1, let child = index.manifests.first else {
        throw ComposeError("expected one platform in the exported image mount source")
      }
      descriptor = child
    }
    guard [MediaTypes.imageManifest, MediaTypes.dockerManifest].contains(descriptor.mediaType)
    else {
      throw ComposeError("image mount source index is nested too deeply")
    }
    guard descriptor.digest == expectedDigest else {
      throw ComposeError("image mount source \(image) changed during staging")
    }
    return try layout.content(descriptor).decode()
  }

  private static func layers(
    _ manifest: Manifest, content: (Descriptor) throws -> LocalContent
  ) throws -> [(URL, Filter)] {
    try manifest.layers.map { layer in
      let filter: Filter
      switch layer.mediaType {
      case MediaTypes.imageLayer, MediaTypes.dockerImageLayer,
        "application/vnd.oci.image.layer.nondistributable.v1.tar",
        "application/vnd.docker.image.rootfs.foreign.diff.tar":
        filter = .none
      case MediaTypes.imageLayerGzip, MediaTypes.dockerImageLayerGzip,
        "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip",
        "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip":
        filter = .gzip
      case MediaTypes.imageLayerZstd, MediaTypes.dockerImageLayerZstd,
        "application/vnd.oci.image.layer.nondistributable.v1.tar+zstd":
        filter = .zstd
      default: throw ComposeError("unsupported image mount layer media type '\(layer.mediaType)'")
      }
      return (try content(layer).path, filter)
    }
  }

  private static func merge(_ layers: [(URL, Filter)], directory: URL) throws -> URL {
    let disk = directory.appendingPathComponent("rootfs.ext4")
    let archive = directory.appendingPathComponent("rootfs.tar")
    let completion = DispatchSemaphore(value: 0)
    let result = Mutex<Result<Void, Error>?>(nil)
    Task.detached {
      do {
        let formatter = try EXT4.Formatter(.init(disk.path))
        try formatter.unlink(path: .init("lost+found"))
        for (path, filter) in layers {
          try await formatter.unpack(source: path, compression: filter)
        }
        try formatter.close()
        try EXT4.EXT4Reader(blockDevice: .init(disk.path)).export(archive: .init(archive.path))
        result.withLock { $0 = .success(()) }
      } catch {
        result.withLock { $0 = .failure(error) }
      }
      completion.signal()
    }
    completion.wait()
    try result.withLock { try $0?.get() }
    return archive
  }

}

private struct ImageBlobCache {
  struct Unavailable: Error {}

  private let blobs: FileHandle
  private let copies: FileHandle
  private let directory: URL

  init(cli: AppleCLI, staging: URL) throws {
    guard let root = try? StoredImageConfig(cli: cli).blobs else { throw Unavailable() }
    let source = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    if source < 0 && errno == ENOENT { throw Unavailable() }
    guard source >= 0 else { throw ComposeError("cannot safely open Apple's image blob cache") }
    blobs = FileHandle(fileDescriptor: source, closeOnDealloc: true)

    directory = staging.appendingPathComponent("cached-blobs", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let destination = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard destination >= 0 else { throw ComposeError("cannot open image blob staging directory") }
    copies = FileHandle(fileDescriptor: destination, closeOnDealloc: true)
  }

  func content(_ digest: ParsedDigest, size: Int64? = nil) throws -> LocalContent {
    let fd = openat(
      blobs.fileDescriptor, digest.encoded, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { throw Unavailable() }
    guard fd >= 0 else {
      throw ComposeError("cannot safely open cached image content for \(digest)")
    }
    defer { close(fd) }
    var attributes = stat()
    guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
      attributes.st_uid == geteuid(), attributes.st_nlink == 1
    else { throw ComposeError("unsafe cached image content for \(digest)") }

    let name = UUID().uuidString
    if fclonefileat(fd, copies.fileDescriptor, name, 0) != 0 {
      if [EXDEV, ENOTSUP, ENOSYS].contains(errno) { throw Unavailable() }
      throw ComposeError("cannot stage cached image content for \(digest)")
    }
    let content = try LocalContent(path: directory.appendingPathComponent(name))
    let count = try content.size()
    guard size.map({ count == $0 }) ?? (count <= UInt64(LocalContent.maxDecodedSize)),
      try ParsedDigest(content.digest()) == digest
    else { throw ComposeError("invalid cached image content for \(digest)") }
    return content
  }
}

struct ImageMountSnapshot {
  let location: URL
  let fingerprint: String

  init?(location: URL) {
    let resolved = location.resolvingSymlinksInPath()
    guard resolved.path == location.standardizedFileURL.path else { return nil }
    let receipt = Self.receiptLocation(location)
    guard let file = try? RuntimeFileSnapshot.readStaged(path: receipt.path),
      file.contents.count == 64,
      file.contents.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    var attributes = stat()
    guard lstat(location.path, &attributes) == 0, attributes.st_uid == geteuid(),
      [S_IFREG, S_IFDIR].contains(attributes.st_mode & S_IFMT)
    else { return nil }
    self.location = location
    fingerprint = String(decoding: file.contents, as: UTF8.self)
  }

  static func receipt(_ location: URL, fingerprint: String) -> RuntimeFile {
    RuntimeFile(
      location: receiptLocation(location), contents: Data(fingerprint.utf8), mode: 0o400)
  }

  private static func receiptLocation(_ location: URL) -> URL {
    let parent = location.deletingLastPathComponent()
    let runtimeFiles = parent.deletingLastPathComponent().deletingLastPathComponent()
    return runtimeFiles.appendingPathComponent(parent.lastPathComponent)
      .appendingPathExtension("image-mount")
  }

  func copy(to payload: URL) throws {
    var files: [ino_t: URL] = [:]
    let manager = FileManager.default
    func copyEntry(_ source: URL, to destination: URL) throws {
      var attributes = stat()
      guard lstat(source.path, &attributes) == 0, attributes.st_uid == geteuid() else {
        throw ComposeError("cannot inspect staged image mount")
      }
      switch attributes.st_mode & S_IFMT {
      case S_IFDIR:
        try ImageMountTree.makeDirectory(destination)
        for name in try manager.contentsOfDirectory(atPath: source.path) {
          try copyEntry(
            source.appendingPathComponent(name), to: destination.appendingPathComponent(name))
        }
        try ImageMountTree.setDirectoryMode(attributes.st_mode & 0o777, at: destination)
      case S_IFREG, S_IFLNK:
        if let first = files[attributes.st_ino] {
          try ImageMountTree.makeHardlink(first, at: destination)
        } else {
          guard
            copyfile(
              source.path, destination.path, nil,
              copyfile_flags_t(COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)) == 0
          else { throw ComposeError("cannot copy staged image mount") }
          if attributes.st_nlink > 1 { files[attributes.st_ino] = destination }
        }
      default:
        throw ComposeError("invalid entry in staged image mount")
      }
    }
    try copyEntry(location, to: payload)
  }
}

struct StagedImageMounts {
  private let directory: URL
  private let files: [(source: URL, location: URL, fingerprint: String)]

  init(_ mounts: [ImageMount], directory: URL, in engine: Engine, images: [ImageTarget: String]?)
    throws
  {
    self.directory = directory
    let manager = FileManager.default
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    do {
      let images = try images ?? engine.mountedImageManifests(mounts)
      var archives: [ImageTarget: URL] = [:]
      files = try mounts.map { mount in
        guard let fingerprint = mount.fingerprint(images) else {
          throw ComposeError("image mount at \(mount.location.path) was not prepared")
        }
        let payload = directory.appendingPathComponent(
          mount.location.deletingLastPathComponent().lastPathComponent)
        switch mount.source {
        case .image(let image, let subpath):
          guard let digest = images[image] else {
            throw ComposeError("image mount source \(image) was not prepared")
          }
          let archive =
            try archives[image]
            ?? ImageMount.archive(
              image, in: engine, directory: directory.appendingPathComponent(UUID().uuidString),
              expectedDigest: digest)
          archives[image] = archive
          try ImageMountTree(archive, image: image).materialize(subpath, at: payload)
        case .snapshot(let snapshot):
          try snapshot.copy(to: payload)
        }
        return (payload, mount.location, fingerprint)
      }
    } catch {
      try? manager.removeItem(at: directory)
      _ = rmdir(directory.deletingLastPathComponent().path)
      throw error
    }
  }

  func install() throws {
    let manager = FileManager.default
    for (source, location, fingerprint) in files {
      try manager.createDirectory(
        at: location.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try manager.moveItem(at: source, to: location)
      try ImageMountSnapshot.receipt(location, fingerprint: fingerprint).install()
    }
  }

  func discard() {
    try? FileManager.default.removeItem(at: directory)
    _ = rmdir(directory.deletingLastPathComponent().path)
  }
}
