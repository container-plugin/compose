import ContainerizationOCI
import CryptoKit
import Darwin
import Foundation
import NIOCore

struct ImagePush: Sendable {
  let target: ImageTarget
  let destination: OCIReference
  let descriptor: Value

  func publish(cli: AppleCLI, quiet: Bool, insecureDomain: String? = nil) async throws {
    try Task.checkCancellation()
    let store = try StoredImageBlobs(cli: cli) { try Task.checkCancellation() }
    let root = try JSONDecoder().decode(
      Descriptor.self, from: JSONEncoder().encode(descriptor))
    let registry = try OCIRegistry(destination, insecure: destination.domain == insecureDomain)
    var transfer = OCIImageTransfer(
      to: registry, progress: quiet ? nil : cli, parent: target.reference)
    do {
      try await transfer.copy(root, from: .store(store), tag: destination.identifier)
    } catch let missing as StoredImageBlobs.Missing {
      guard let (manifest, platform) = try store.fallback(for: root) else {
        throw ComposeError("missing image content \(missing.digest) for \(target.reference)")
      }
      var retry = OCIImageTransfer(
        to: registry, progress: quiet ? nil : cli, parent: target.reference)
      try await retry.copy(manifest, from: .store(store), tag: destination.identifier)
      let warning =
        "Pushed only \(platform) manifest \(manifest.digest) to \(target.reference) "
        + "because the local store has an incomplete image index \(root.digest)"
      cli.progressWarning(warning, resource: .named(target.reference), text: warning)
    }
  }
}

struct StoredImageBlobs: Sendable {
  struct Missing: Error {
    let digest: String
  }

  private let directory: FileHandle

  init(cli: AppleCLI, check: (() throws -> Void)? = nil) throws {
    let path = try StoredImageConfig(cli: cli, check: check).blobs.path
    guard let canonical = realpath(path, nil) else {
      throw ComposeError("cannot locate Apple's image content store")
    }
    defer { free(canonical) }
    let fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw ComposeError("cannot open Apple's image content store") }
    directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  func reader(_ descriptor: Descriptor) throws -> FileHandle {
    let digest = try ParsedDigest(parsing: descriptor.digest)
    let fd = openat(
      directory.fileDescriptor, digest.encoded, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { throw Missing(digest: descriptor.digest) }
    guard fd >= 0 else { throw ComposeError("cannot read image content \(digest)") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size == descriptor.size
    else { throw ComposeError("invalid image content for \(digest)") }
    return file
  }

  func document(_ descriptor: Descriptor) throws -> Data {
    let file = try reader(descriptor)
    guard descriptor.size <= LocalContent.maxDecodedSize,
      let data = try file.read(upToCount: Int(descriptor.size) + 1),
      data.count == descriptor.size,
      ParsedDigest(SHA256.hash(data: data)).description == descriptor.digest
    else { throw ComposeError("invalid image document \(descriptor.digest)") }
    return data
  }

  func fallback(for root: Descriptor) throws -> (manifest: Descriptor, platform: ImagePlatform)? {
    guard [MediaTypes.index, MediaTypes.dockerManifestList].contains(root.mediaType) else {
      return nil
    }
    var candidates: [(manifest: Descriptor, platform: ImagePlatform)] = []
    var missingManifestContent = false
    var visited = Set<String>()
    func visit(_ descriptor: Descriptor, depth: Int) throws {
      try Task.checkCancellation()
      guard depth <= 16 else { throw ComposeError("image index is nested too deeply") }
      if [MediaTypes.index, MediaTypes.dockerManifestList].contains(descriptor.mediaType) {
        guard visited.insert(descriptor.digest).inserted else { return }
        let data: Data
        do { data = try document(descriptor) } catch is Missing { return }
        let index = try JSONDecoder().decode(ContainerizationOCI.Index.self, from: data)
        guard index.schemaVersion == 2 else { throw ComposeError("invalid image index") }
        for child in index.manifests { try visit(child, depth: depth + 1) }
        return
      }
      guard [MediaTypes.imageManifest, MediaTypes.dockerManifest].contains(descriptor.mediaType)
      else { return }
      do {
        let manifest = try JSONDecoder().decode(Manifest.self, from: document(descriptor))
        guard manifest.schemaVersion == 2 else { throw ComposeError("invalid image manifest") }
        for child in [manifest.config] + manifest.layers { try reader(child).close() }
        guard descriptor.annotations?["vnd.docker.reference.type"] == nil else { return }
        let platform =
          try descriptor.platform
          ?? JSONDecoder().decode(Platform.self, from: document(manifest.config))
        candidates.append((descriptor, try ImagePlatform(platform.description)))
      } catch is Missing {
        missingManifestContent = true
      }
    }
    try visit(root, depth: 0)
    guard missingManifestContent else { return nil }
    if candidates.count <= 1 { return candidates.first }
    let linuxARM64Preference = [
      "linux/arm64", "linux/arm/v8", "linux/arm/v7", "linux/arm/v6", "linux/arm/v5",
    ]
    for platform in linuxARM64Preference {
      if let match = candidates.first(where: { $0.platform.description == platform }) {
        return match
      }
    }
    throw ComposeError(
      "multiple complete image manifests are available but none matches linux/arm64")
  }
}

struct ImageLayerStream: AsyncSequence, Sendable {
  let descriptor: Descriptor
  let file: FileHandle

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(file: file, digest: descriptor.digest, remaining: descriptor.size)
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    let file: FileHandle
    let digest: String
    var remaining: Int64
    var hash = SHA256()

    mutating func next() async throws -> ByteBuffer? {
      try Task.checkCancellation()
      guard remaining >= 0 else { return nil }
      let data = try file.read(upToCount: Int(Swift.min(1024 * 1024 - 1, remaining)) + 1) ?? Data()
      remaining -= Int64(data.count)
      guard remaining >= 0, !data.isEmpty || remaining == 0 else {
        throw ComposeError("unexpected image content length for \(digest)")
      }
      hash.update(data: data)
      if remaining == 0 {
        try file.close()
        guard ParsedDigest(hash.finalize()).description == digest else {
          throw ComposeError("invalid image content for \(digest)")
        }
        remaining = -1
      }
      return data.isEmpty ? nil : ByteBuffer(bytes: data)
    }
  }
}
