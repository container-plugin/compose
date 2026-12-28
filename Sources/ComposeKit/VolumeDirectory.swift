import Darwin
import Foundation

struct VolumeDirectory: Sendable {
  private let path: String
  private let device: dev_t
  private let inode: ino_t

  init(_ path: String) throws {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      let canonical = realpath(path, nil)
    else {
      throw ComposeError("invalid bind volume directory \(path)")
    }
    defer { free(canonical) }
    self.path = String(cString: canonical)
    device = info.st_dev
    inode = info.st_ino
  }

  private func openDirectory() throws -> Int32 {
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw copyPathError("cannot open bind volume", path) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
      close(fd)
      throw ComposeError("bind volume directory changed during creation: \(path)")
    }
    return fd
  }

  func isEmpty() throws -> Bool {
    let fd = try openDirectory()
    defer { close(fd) }
    return try isEmpty(fd)
  }

  private func isEmpty(_ fd: Int32) throws -> Bool {
    try forEachDirectoryEntry(fd, path: path) { _ in false }
  }

  func populate(from image: URL, target: String, scratch: URL) throws {
    let manager = FileManager.default
    let destination = try openDirectory()
    defer { close(destination) }
    guard flock(destination, LOCK_EX) == 0 else {
      throw copyPathError("cannot lock bind volume", path)
    }
    guard try isEmpty(destination) else { return }
    let stage = try manager.url(
      for: .itemReplacementDirectory, in: .userDomainMask,
      appropriateFor: URL(fileURLWithPath: path, isDirectory: true), create: true)
    defer { try? manager.removeItem(at: stage) }
    guard
      let contents = try PathCopy.stageBindContents(
        target, from: image, in: stage, scratch: scratch)
    else { return }
    guard chmod(contents.path, 0o700) == 0 else {
      throw copyPathError("cannot prepare bind volume", path)
    }
    let source = open(contents.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard source >= 0 else { throw copyPathError("cannot open staged bind volume", path) }
    defer { close(source) }
    let names = try manager.contentsOfDirectory(atPath: contents.path)
    guard try isEmpty(destination) else { return }
    for name in names {
      guard renameatx_np(source, name, destination, name, UInt32(RENAME_EXCL)) == 0 else {
        throw copyPathError("cannot initialize bind volume", path)
      }
    }
  }
}

@discardableResult
func forEachDirectoryEntry(
  _ fd: Int32, path: String, _ visit: (String) throws -> Bool
) throws -> Bool {
  let reader = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
  guard reader >= 0 else { throw copyPathError("cannot inspect bind directory", path) }
  guard let stream = fdopendir(reader) else {
    let error = copyPathError("cannot read bind directory", path)
    close(reader)
    throw error
  }
  defer { closedir(stream) }
  while true {
    errno = 0
    guard let entry = readdir(stream) else {
      guard errno == 0 else { throw copyPathError("cannot read bind directory", path) }
      return true
    }
    let name = withUnsafeBytes(of: entry.pointee.d_name) {
      String(validating: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
    }
    guard let name else { throw ComposeError("invalid file name in bind directory \(path)") }
    if name != "." && name != "..", try !visit(name) { return false }
  }
}
