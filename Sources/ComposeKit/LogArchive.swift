import Darwin
import Foundation
import zlib

struct LogArchive {
  private static let origin = "com.container-compose.log-inode"
  private static let chunkSize = 65536

  let handle: FileHandle
  let inode: ino_t
  let compressed: Bool

  init(url: URL) throws {
    handle = try Self.open(url)
    var original: ino_t = 0
    let size = fgetxattr(
      handle.fileDescriptor, Self.origin, &original, MemoryLayout<ino_t>.size, 0, 0)
    if size == MemoryLayout<ino_t>.size {
      compressed = true
      inode = original
    } else {
      guard size < 0 && (errno == ENOATTR || errno == ENOTSUP) else {
        throw ComposeError("cannot read rotated service output identity")
      }
      compressed = false
      inode = try Self.inode(handle)
    }
  }

  static func paths(for url: URL) throws -> [(Int, URL)] {
    let directory = url.deletingLastPathComponent()
    let prefix = url.lastPathComponent + "."
    return try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap {
      name -> (Int, URL)? in
      guard name.hasPrefix(prefix), let index = Int(name.dropFirst(prefix.count)), index > 0,
        name == prefix + String(index)
      else { return nil }
      return (index, directory.appendingPathComponent(name))
    }.sorted { $0.0 < $1.0 }
  }

  static func inode(_ file: FileHandle) throws -> ino_t {
    var info = stat()
    guard fstat(file.fileDescriptor, &info) == 0 else {
      throw ComposeError("cannot identify managed service output")
    }
    return info.st_ino
  }

  private static func open(_ url: URL) throws -> FileHandle {
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw ComposeError("cannot open rotated service output") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  static func compress(_ url: URL) throws {
    let source = try open(url)
    let pending = url.deletingPathExtension().appendingPathExtension("compressing")
    let fd = Darwin.open(pending.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw ComposeError("cannot create compressed service output") }
    defer { _ = unlink(pending.path) }
    let target = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

    // Followers identify the same segment before and after its archive is compressed.
    var original = try inode(source)
    guard fsetxattr(fd, origin, &original, MemoryLayout<ino_t>.size, 0, 0) == 0 else {
      throw ComposeError("cannot save compressed service output identity")
    }
    try withGzip(target, mode: "wb") { gzip in
      while let bytes = try source.read(upToCount: chunkSize), !bytes.isEmpty {
        let written = bytes.withUnsafeBytes {
          gzwrite(gzip, $0.baseAddress, UInt32($0.count))
        }
        guard written == bytes.count else { throw ComposeError("cannot write compressed output") }
      }
    }
    guard rename(pending.path, url.path) == 0 else {
      throw ComposeError("cannot replace rotated service output with compressed output")
    }
  }

  func inflate(_ receive: (Data) throws -> Void) throws {
    try Self.withGzip(handle, mode: "rb") { gzip in
      var bytes = Data(count: Self.chunkSize)
      while true {
        let count = bytes.withUnsafeMutableBytes {
          gzread(gzip, $0.baseAddress, UInt32($0.count))
        }
        guard count >= 0 else { throw ComposeError("cannot read compressed output") }
        if count == 0 { return }
        try receive(bytes.prefix(Int(count)))
      }
    }
  }

  private static func withGzip(
    _ file: FileHandle, mode: String, _ action: (gzFile) throws -> Void
  ) throws {
    let fd = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0)
    guard fd >= 0 else { throw ComposeError("cannot duplicate compressed output descriptor") }
    guard let gzip = gzdopen(fd, mode) else {
      close(fd)
      throw ComposeError("cannot open compressed output stream")
    }
    do { try action(gzip) } catch {
      gzclose(gzip)
      throw error
    }
    guard gzclose(gzip) == Z_OK else {
      throw ComposeError("cannot finish compressed output stream")
    }
  }
}
