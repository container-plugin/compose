import CryptoKit
import Darwin
import Foundation

struct RuntimeFileSnapshot {
  let receipt: RuntimeFile
  private let location: URL

  init(_ file: RuntimeFile, receiptLocation: URL) {
    location = file.location
    var state = Data(SHA256.hash(data: file.contents))
    state.append(UInt8(file.mode >> 8))
    state.append(UInt8(truncatingIfNeeded: file.mode))
    receipt = RuntimeFile(
      location: receiptLocation, contents: state, mode: 0o600)
  }

  var current: Bool {
    FileManager.default.fileExists(atPath: location.path)
      && (try? Data(contentsOf: receipt.location)) == receipt.contents
  }

  static func read(path: String) throws -> Data {
    try withRegularFile(path: path) { handle, _ in try handle.readToEnd() ?? Data() }
  }

  static func openPrivate(_ location: URL, mode: Int32) -> Int32 {
    let home = FileManager.default.homeDirectoryForCurrentUser.path + "/"
    guard location.path.hasPrefix(home) else { return -1 }
    let parts = location.path.dropFirst(home.count).split(separator: "/")
    guard let leaf = parts.last, parts.allSatisfy({ $0 != "." && $0 != ".." }) else { return -1 }
    let flags = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    var directory = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { return -1 }
    defer { close(directory) }
    for part in parts.dropLast() {
      let next = openat(directory, String(part), O_RDONLY | O_DIRECTORY | flags)
      guard next >= 0 else { return -1 }
      close(directory)
      directory = next
    }
    let file = openat(directory, String(leaf), mode | flags)
    guard file >= 0 else { return -1 }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0
    else {
      close(file)
      errno = EPERM
      return -1
    }
    return file
  }

  static func readPrivate(_ location: URL) throws -> Data {
    let fd = openPrivate(location, mode: O_RDONLY)
    guard fd >= 0 else { throw ComposeError("cannot verify a managed Compose file") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    return try handle.readToEnd() ?? Data()
  }

  static func readStaged(path: String) throws -> RuntimeFile {
    try withRegularFile(path: path) { handle, attributes in
      let mode = attributes.st_mode & 0o777
      guard attributes.st_uid == geteuid(), attributes.st_nlink == 1, mode & 0o222 == 0 else {
        throw ComposeError("invalid staged Compose file at '\(path)'")
      }
      return RuntimeFile(
        location: URL(fileURLWithPath: path), contents: try handle.readToEnd() ?? Data(), mode: mode
      )
    }
  }

  private static func withRegularFile<T>(
    path: String, read: (FileHandle, stat) throws -> T
  ) throws -> T {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw ComposeError("cannot open a Compose file source at '\(path)'") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var attributes = stat()
    guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else {
      throw ComposeError("Compose file source at '\(path)' must be a regular file")
    }
    return try read(handle, attributes)
  }
}
