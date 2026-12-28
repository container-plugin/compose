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
      throw ComposeError("missing image content \(missing.digest) for \(target.reference)")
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
