import ContainerizationArchive
import Darwin
import Foundation

struct ImageMountTree {
  private enum Node {
    case directory(mode_t)
    case file(mode_t)
    case symlink(String)
    case hardlink([String])
    case unsupported

    var isDirectory: Bool {
      if case .directory = self { return true }
      return false
    }
  }

  private let archive: URL
  private let image: ImageTarget
  private let nodes: [[String]: Node]

  init(_ archive: URL, image: ImageTarget) throws {
    self.archive = archive
    self.image = image
    let reader = try ArchiveReader(file: archive)
    var nodes: [[String]: Node] = [[]: .directory(0o755)]
    for (entry, _) in reader.makeStreamingIterator() {
      guard let raw = entry.path, let path = Self.path(raw), !path.isEmpty else {
        throw ComposeError("invalid path in image mount source \(image)")
      }
      let node: Node
      let mode = mode_t(entry.permissions & 0o777)
      if let link = entry.hardlink {
        guard let target = Self.path(link), !target.isEmpty else {
          throw ComposeError("invalid hard link in image mount source \(image)")
        }
        node = .hardlink(target)
      } else {
        switch entry.fileType {
        case .directory: node = .directory(mode)
        case .regular: node = .file(mode)
        case .symbolicLink:
          guard let target = entry.symlinkTarget, !target.isEmpty, !target.utf8.contains(0) else {
            throw ComposeError("invalid symbolic link in image mount source \(image)")
          }
          node = .symlink(target)
        default: node = .unsupported
        }
      }
      guard nodes.updateValue(node, forKey: path) == nil else {
        throw ComposeError("duplicate path in image mount source \(image)")
      }
    }
    try reader.throwIfStreamFailed()
    guard nodes.keys.allSatisfy({ $0.isEmpty || nodes[Array($0.dropLast())]?.isDirectory == true })
    else { throw ComposeError("image mount source \(image) contains a non-directory parent") }
    self.nodes = nodes
  }

  static func path(_ raw: String) -> [String]? {
    guard !raw.utf8.contains(0) else { return nil }
    var result: [String] = []
    for component in raw.split(separator: "/") {
      switch component {
      case ".": continue
      case "..":
        guard result.popLast() != nil else { return nil }
      default: result.append(String(component))
      }
    }
    return result
  }

  private func contentPath(_ path: [String]) throws -> [String] {
    var target = path
    var seen: Set<[String]> = []
    while case .hardlink(let next) = nodes[target] {
      guard seen.insert(target).inserted else {
        throw ComposeError("cyclic hard link in image mount source \(image)")
      }
      target = next
    }
    if target != path {
      switch nodes[target] {
      case .file, .symlink: break
      default: throw ComposeError("missing hard link target in image mount source \(image)")
      }
    }
    return target
  }

  private func resolve(_ requested: [String]) throws -> [String] {
    var pending = Array(requested.reversed())
    var path: [String] = []
    var links = 0
    while let component = pending.popLast() {
      switch component {
      case ".": continue
      case "..":
        guard path.popLast() != nil else {
          throw ComposeError("volumes.image.subpath must stay inside the source image")
        }
      default:
        let next = path + [component]
        guard let node = nodes[try contentPath(next)] else {
          throw ComposeError(
            "volumes.image.subpath '\(requested.joined(separator: "/"))' was not found in \(image)")
        }
        if case .symlink(let target) = node {
          links += 1
          guard !target.hasPrefix("/"), links <= 40 else {
            throw ComposeError("volumes.image.subpath must resolve inside the source image")
          }
          pending.append(contentsOf: target.split(separator: "/").reversed().map(String.init))
        } else {
          guard pending.isEmpty || node.isDirectory else {
            throw ComposeError("volumes.image.subpath has a non-directory parent")
          }
          path = next
        }
      }
    }
    return path
  }

  func materialize(_ requested: [String], at payload: URL) throws {
    let root = try resolve(requested)
    var directories: [(URL, mode_t)] = []
    var hardlinks: [(URL, URL)] = []
    var files: [[String]: (URL, mode_t)] = [:]
    var symlinks: [[String]: (URL, String)] = [:]

    let paths = nodes.keys.filter { $0.starts(with: root) }.sorted {
      $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count < $1.count
    }
    for path in paths {
      let destination = path.dropFirst(root.count).reduce(payload) { $0.appendingPathComponent($1) }
      let content = try contentPath(path)
      switch nodes[content] {
      case .directory(let mode):
        try Self.makeDirectory(destination)
        directories.append((destination, mode | 0o700))
      case .file(let mode):
        if let (first, _) = files[content] {
          hardlinks.append((first, destination))
        } else {
          files[content] = (destination, mode)
        }
      case .symlink(let target):
        if let (first, _) = symlinks[content] {
          hardlinks.append((first, destination))
        } else {
          symlinks[content] = (destination, target)
        }
      default:
        throw ComposeError("unsupported entry in image mount source \(image)")
      }
    }

    if !files.isEmpty {
      let reader = try ArchiveReader(file: archive)
      for (entry, data) in reader.makeStreamingIterator() {
        if let path = entry.path.flatMap(Self.path),
          let (destination, mode) = files.removeValue(forKey: path)
        {
          try Self.copy(data, to: destination, mode: mode)
        }
        if files.isEmpty { break }
      }
      try reader.throwIfStreamFailed()
      guard files.isEmpty else { throw ComposeError("missing file in image mount source \(image)") }
    }

    // Install guest symlinks only after all access to file data and directories.
    for (destination, target) in symlinks.values {
      guard symlink(target, destination.path) == 0 else {
        throw ComposeError("cannot stage symbolic link in image mount source \(image)")
      }
    }
    for (source, destination) in hardlinks { try Self.makeHardlink(source, at: destination) }
    for (destination, mode) in directories.reversed() {
      try Self.setDirectoryMode(mode, at: destination)
    }
  }

  static func makeDirectory(_ url: URL) throws {
    guard mkdir(url.path, 0o700) == 0 else {
      throw ComposeError("cannot stage image mount directory: \(String(cString: strerror(errno)))")
    }
  }

  static func setDirectoryMode(_ mode: mode_t, at url: URL) throws {
    guard chmod(url.path, mode) == 0 else {
      throw ComposeError("cannot set permissions on an image mount directory")
    }
  }

  static func makeHardlink(_ source: URL, at destination: URL) throws {
    guard linkat(AT_FDCWD, source.path, AT_FDCWD, destination.path, 0) == 0 else {
      throw ComposeError("cannot stage hard link in image mount")
    }
  }

  private static func copy(_ data: ArchiveEntryReader, to url: URL, mode: mode_t) throws {
    let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      throw ComposeError("cannot stage image mount file: \(String(cString: strerror(errno)))")
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var bytes = [UInt8](repeating: 0, count: 128 * 1024)
    while true {
      let count = bytes.withUnsafeMutableBufferPointer { buffer in
        data.read(buffer.baseAddress!, maxLength: buffer.count)
      }
      guard count >= 0 else { throw ComposeError("cannot read image mount file") }
      if count == 0 { break }
      try handle.write(contentsOf: bytes.prefix(count))
    }
    guard fchmod(descriptor, mode) == 0 else {
      throw ComposeError("cannot set permissions on an image mount file")
    }
  }
}
