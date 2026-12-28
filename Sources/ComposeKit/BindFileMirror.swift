import Darwin
import Foundation

// Apple removes directory shares that also serve as holding directories for file mounts.
// A hard link in another share fails with EACCES once the guest reads the original inode.
struct BindFileMirror {
  let source: BindMountIdentity
  let directory: URL
  let target: String

  var location: URL { Self.location(in: directory, target: target) }

  private static func location(in directory: URL, target: String) -> URL {
    stagedMountLocation(in: directory, key: digest("mirror/" + target))
  }

  private struct Receipt: Codable {
    let path: String
    let identity: Data
  }

  private static func receipt(in directory: URL, target: String) -> URL {
    directory.appendingPathComponent(digest("mirror/" + target)).appendingPathExtension("origin")
  }

  func install() throws {
    try RuntimeFile(location: location, contents: Data(), mode: 0o600).install()
    guard let copy = BindMountIdentity(location.path) else {
      throw ComposeError("cannot verify staged file for \(target)")
    }
    let receipt = Receipt(
      path: source.path, identity: copy.receipt(in: directory, target: target).contents)
    try RuntimeFile(
      location: Self.receipt(in: directory, target: target),
      contents: JSONEncoder().encode(receipt), mode: 0o600
    ).install()
    try Files(source: source, copy: copy).refresh()
  }

  static func original(in directory: URL, target: String, mounted path: String)
    -> BindMountIdentity?
  {
    let location = location(in: directory, target: target)
    guard path == location.path || path == location.resolvingSymlinksInPath().path,
      let bytes = try? RuntimeFileSnapshot.read(path: receipt(in: directory, target: target).path),
      let proof = try? JSONDecoder().decode(Receipt.self, from: bytes),
      let copy = BindMountIdentity(location.path),
      copy.receipt(in: directory, target: target).contents == proof.identity,
      let source = BindMountIdentity(proof.path), source.path == proof.path,
      source.info.st_mode & S_IFMT == S_IFREG
    else { return nil }
    let expected = source.receipt(in: directory, target: target)
    guard (try? RuntimeFileSnapshot.read(path: expected.location.path)) == expected.contents
    else { return nil }
    return source
  }

  static func observe(_ record: ContainerRecord) throws -> [Observation] {
    guard let project = record.project else { return [] }
    let directory = Project.runtimeFiles(project: project, id: record.id)
    return try record.raw["configuration"]["mounts"].array.compactMap { mount in
      guard let target = mount["destination"].string, let path = mount["source"].string,
        !mount["type"]["virtiofs"].isNull, mount["options"].strings.contains("ro")
      else { return nil }
      let expected = location(in: directory, target: target)
      guard path == expected.path || path == expected.resolvingSymlinksInPath().path else {
        return nil
      }
      guard let source = original(in: directory, target: target, mounted: path) else {
        throw ComposeError("bind source changed for \(target). Run up to recreate \(record.id)")
      }
      return try BindFileMirror(source: source, directory: directory, target: target).observe()
    }
  }

  func observe() throws -> Observation {
    guard let copy = BindMountIdentity(location.path) else {
      throw ComposeError("missing staged file for \(target)")
    }
    return try Observation(files: Files(source: source, copy: copy), target: target)
  }

  final class Observation {
    private let events: DispatchSourceFileSystemObject

    fileprivate init(files: Files, target: String) throws {
      let eventQueue = DispatchQueue(label: "compose.bind")
      events = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: files.input.fileDescriptor, eventMask: [.write, .extend, .attrib],
        queue: eventQueue)
      events.setEventHandler {
        do { try files.refresh() } catch {
          warn("cannot update file mount \(target): \(error.localizedDescription)")
        }
      }
      events.setCancelHandler { try? files.input.close() }
      events.activate()
      do {
        try eventQueue.sync { try files.refresh() }
      } catch {
        events.cancel()
        throw error
      }
    }

    deinit { events.cancel() }
  }

  fileprivate struct Files: Sendable {
    let input: FileHandle
    let output: FileHandle

    init(source: BindMountIdentity, copy: BindMountIdentity) throws {
      input = try Self.openFile(source, O_RDONLY)
      guard copy.info.st_uid == geteuid(), copy.info.st_nlink == 1, !source.matches(copy.info)
      else { throw ComposeError("invalid bind staging file") }
      let mode = copy.info.st_mode & 0o777
      if mode & 0o200 == 0 {
        let staged = try Self.openFile(copy, O_RDONLY)
        guard fchmod(staged.fileDescriptor, mode | 0o200) == 0 else {
          throw copyPathError("cannot prepare staged file", copy.path)
        }
        defer { _ = fchmod(staged.fileDescriptor, mode) }
        output = try Self.openFile(copy, O_WRONLY)
      } else {
        output = try Self.openFile(copy, O_WRONLY)
      }
    }

    private static func openFile(_ file: BindMountIdentity, _ access: Int32) throws -> FileHandle {
      let fd = open(file.path, access | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { throw copyPathError("cannot open file mount", file.path) }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var info = stat()
      guard fstat(fd, &info) == 0, file.matches(info), info.st_mode & S_IFMT == S_IFREG else {
        throw ComposeError("file mount changed before startup")
      }
      return handle
    }

    func refresh() throws {
      var info = stat()
      guard fstat(input.fileDescriptor, &info) == 0, info.st_size >= 0 else {
        throw ComposeError("cannot inspect file mount")
      }
      try input.seek(toOffset: 0)
      try output.seek(toOffset: 0)
      var remaining = info.st_size
      while remaining > 0 {
        guard let chunk = try input.read(upToCount: min(64 * 1024, Int(remaining))),
          !chunk.isEmpty
        else { break }
        try output.write(contentsOf: chunk)
        remaining -= Int64(chunk.count)
      }
      try output.truncate(atOffset: UInt64(info.st_size - remaining))
      guard fchmod(output.fileDescriptor, info.st_mode & 0o777) == 0 else {
        throw ComposeError("cannot update file mount permissions")
      }
    }
  }
}
