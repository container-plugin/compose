import ContainerizationArchive
import Darwin
import Foundation

struct BindCopy {
  let source: BindMountIdentity
  let target: String

  final class Stage {
    let directory: URL
    let handle: FileHandle
    private var members: [[String]: Member] = [:]

    private struct Member {
      let kind: mode_t
      let permissions: mode_t
    }

    var names: [String] { members.keys.filter { $0.count == 1 }.map { $0[0] }.sorted() }

    private static let systemTemporary = "/private/tmp"

    init(for upload: Upload, in scratch: URL) throws {
      guard
        let (directory, handle) = try Self.makeDirectory(in: scratch.path, for: upload)
          ?? Self.makeDirectory(in: Self.systemTemporary, for: upload)
      else {
        throw ComposeError(
          "cannot stage bind copy on the same filesystem with destination group \(upload.group)")
      }
      self.directory = directory
      self.handle = handle
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static func makeDirectory(in path: String, for upload: Upload) throws -> (
      URL, FileHandle
    )? {
      let source = upload.bind.source
      guard path != source.path, !path.hasPrefix(source.path + "/") else { return nil }
      let parent = try Entry(opening: path, relativeTo: AT_FDCWD)
      guard parent.kind == S_IFDIR, parent.info.st_dev == source.info.st_dev,
        let parentHandle = parent.handle
      else { return nil }
      defer { withExtendedLifetime(parentHandle) {} }
      let parentFD = parentHandle.fileDescriptor
      if path == systemTemporary {
        guard parent.info.st_uid == 0, parent.info.st_mode & S_ISVTX != 0,
          parent.info.st_gid == upload.group
        else { return nil }
        try upload.bind.requireNoACL(parentFD)
      }

      let name = "compose-cp-bind." + UUID().uuidString
      let directory = URL(fileURLWithPath: path).appendingPathComponent(name, isDirectory: true)
      guard mkdirat(parentFD, name, 0o700) == 0 else {
        throw copyPathError("cannot create bind copy spool", directory.path)
      }
      var keep = false
      defer { if !keep { _ = unlinkat(parentFD, name, AT_REMOVEDIR) } }
      let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
      guard fd >= 0 else { throw copyPathError("cannot open bind copy spool", directory.path) }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_dev == source.info.st_dev,
        info.st_mode & 0o7777 == 0o700
      else { throw ComposeError("cannot verify private bind copy spool") }
      try upload.bind.requireNoACL(fd)
      guard info.st_gid == upload.group || fchown(fd, uid_t.max, upload.group) == 0 else {
        return nil
      }
      keep = true
      return (directory, handle)
    }

    func record(_ entry: WriteEntry) throws -> Bool {
      guard let path = entry.path else { throw ComposeError("bind archive entry has no name") }
      let parts = path.split(separator: "/").filter { $0 != "." }.map(String.init)
      guard parts.allSatisfy(Entry.validName) else {
        throw ComposeError("invalid bind archive path: \(path)")
      }
      let kind: mode_t
      switch entry.fileType {
      case .directory:
        if parts.isEmpty { return false }
        kind = S_IFDIR
      case .regular:
        kind = S_IFREG
      case .symbolicLink:
        guard parts.count > 1, let target = entry.symlinkTarget, !target.isEmpty,
          !target.hasPrefix("/"), !target.utf8.contains(0),
          !target.split(separator: "/").contains("..")
        else { throw ComposeError("symbolic link could leave the new bind tree: \(path)") }
        kind = S_IFLNK
      default:
        throw ComposeError("unsupported bind archive entry: \(path)")
      }
      guard !parts.isEmpty, members[parts] == nil else {
        throw ComposeError("invalid bind archive path: \(path)")
      }
      members[parts] = Member(kind: kind, permissions: entry.permissions)
      if kind == S_IFDIR { entry.permissions = 0o700 }
      return true
    }

    fileprivate func verify(for upload: Upload) throws {
      let spool = handle.fileDescriptor
      var info = stat()
      guard fstat(spool, &info) == 0, info.st_uid == geteuid(), info.st_gid == upload.group,
        info.st_mode & 0o7777 == 0o700, info.st_dev == upload.bind.source.info.st_dev
      else { throw ComposeError("cannot stage bind copy on the same filesystem") }
      try upload.bind.requireNoACL(spool)

      var remaining = Set(members.keys)
      func verifyContents(_ fd: Int32, at path: [String]) throws {
        try forEachDirectoryEntry(fd, path: directory.path) { name in
          let parts = path + [name]
          var info = stat()
          guard let member = members[parts], remaining.remove(parts) != nil,
            fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
            info.st_mode & S_IFMT == member.kind, info.st_uid == geteuid(),
            info.st_gid == upload.group, info.st_dev == upload.bind.source.info.st_dev
          else { throw ComposeError("cannot verify staged bind archive entry: \(name)") }
          if member.kind == S_IFDIR {
            let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard child >= 0 else { throw copyPathError("cannot open staged directory", name) }
            defer { close(child) }
            try upload.bind.requireNoACL(child)
            try verifyContents(child, at: parts)
          }
          return true
        }
      }
      try verifyContents(spool, at: [])
      guard remaining.isEmpty else {
        throw ComposeError("bind archive has missing or colliding paths")
      }
    }

    fileprivate func install(_ commit: (String) throws -> Void) throws {
      let directories = Dictionary(
        grouping: members.filter { $0.value.kind == S_IFDIR }, by: { $0.key[0] })
      let fd = handle.fileDescriptor
      for name in names {
        // Keep uninstalled directories accessible until their tree is ready to publish.
        let tree = directories[name, default: []].sorted { $0.key.count > $1.key.count }
        var installed = false
        defer {
          if !installed {
            for (path, _) in tree.reversed() {
              _ = fchmodat(fd, path.joined(separator: "/"), 0o700, AT_SYMLINK_NOFOLLOW)
            }
          }
        }
        for (path, member) in tree {
          let relative = path.joined(separator: "/")
          guard fchmodat(fd, relative, member.permissions, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw copyPathError("cannot set staged directory permissions at", relative)
          }
        }
        try commit(name)
        installed = true
      }
    }
  }

  struct Upload {
    let bind: BindCopy
    let parent: [String]
    let name: String?
    let group: gid_t

    var key: String {
      ([bind.source.path] + parent + (name.map { [$0] } ?? [])).joined(separator: "/")
    }

    func prepare(_ staging: Stage) throws {
      try staging.verify(for: self)
      try validateDestination(in: bind.openRoot(), names: staging.names)
    }

    func install(_ staging: Stage) throws {
      let root = try bind.openRoot()
      let names = staging.names
      try validateDestination(in: root, names: names)
      guard let rootHandle = root.handle else { throw ComposeError("missing bind copy root") }
      let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
      try staging.install { name in
        let path = (parent + [name]).joined(separator: "/")
        guard
          renameatx_np(
            staging.handle.fileDescriptor, name, rootHandle.fileDescriptor, path, flags) == 0
        else { throw copyPathError("cannot install new bind entry at", bind.target + "/" + path) }
      }
    }

    private func validateDestination(in root: Entry, names: [String]) throws {
      let destination = try bind.directory(parent[...], in: root)
      guard let handle = destination.handle, destination.info.st_gid == group else {
        throw ComposeError("bind destination ownership changed during copy")
      }
      try bind.requireNoACL(handle.fileDescriptor)
      for name in names { try bind.requireMissing(name, under: parent, in: destination) }
    }
  }

  func upload(_ remaining: [String], sourceName: String?, directoryRequired: Bool) throws -> Upload
  {
    let root = try openRoot()
    let parent: Entry
    let path: [String]
    let name: String?
    if let sourceName, let leaf = remaining.last {
      let ancestor = try directory(remaining.dropLast(), in: root)
      if try entryMode(leaf, in: ancestor) == S_IFDIR {
        parent = try directory(remaining[...], in: root)
        path = remaining
        name = sourceName == "." ? nil : sourceName
      } else {
        guard !directoryRequired else {
          throw ComposeError("copy destination must be a directory in \(target)")
        }
        parent = ancestor
        path = Array(remaining.dropLast())
        name = leaf
      }
    } else {
      parent = try directory(remaining[...], in: root)
      path = remaining
      name = sourceName == "." ? nil : sourceName
    }
    if let name { try requireMissing(name, under: path, in: parent) }
    guard let handle = parent.handle else { throw ComposeError("missing bind copy parent") }
    try requireNoACL(handle.fileDescriptor)
    return Upload(bind: self, parent: path, name: name, group: parent.info.st_gid)
  }

  private func requireNoACL(_ fd: Int32) throws {
    if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
      acl_free(UnsafeMutableRawPointer(acl))
      throw ComposeError("cannot reproduce inherited permissions for a bind with a host ACL")
    }
    guard errno == ENOENT else { throw copyPathError("cannot inspect bind ACL at", target) }
  }

  private func openRoot() throws -> Entry {
    let root = try Entry(opening: source.path, relativeTo: AT_FDCWD)
    guard root.kind == S_IFDIR, source.matches(root.info) else {
      throw ComposeError("cannot verify bind source for \(target)")
    }
    return root
  }

  private func directory(_ path: ArraySlice<String>, in root: Entry) throws -> Entry {
    var directory = root
    for name in path {
      directory = try directory.child(name)
      guard directory.kind == S_IFDIR else {
        throw ComposeError("copy parent is a link or not a directory in \(target)")
      }
    }
    return directory
  }

  private func requireMissing(_ name: String, under path: [String], in parent: Entry) throws {
    guard try entryMode(name, in: parent) == nil else {
      let destination = ([target] + path + [name]).joined(separator: "/")
      throw ComposeError("refusing to overwrite an existing bind entry at \(destination)")
    }
  }

  private func entryMode(_ name: String, in parent: Entry) throws -> mode_t? {
    guard let handle = parent.handle, Entry.validName(name) else {
      throw ComposeError("invalid bind entry name")
    }
    var info = stat()
    guard fstatat(handle.fileDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw copyPathError("cannot inspect bind entry", name)
    }
    return info.st_mode & S_IFMT
  }

  func export(_ remaining: [String], follow: Bool, to archive: URL) throws {
    let root = try Entry(opening: source.path, relativeTo: AT_FDCWD)
    guard source.matches(root.info), source.path != "/",
      !archive.resolvingSymlinksInPath().path.hasPrefix(source.path + "/")
    else { throw ComposeError("cannot verify bind source for \(target)") }
    let selected = try resolve(remaining, in: root, follow: follow)
    let writer = try ArchiveWriter(format: .pax, filter: .none, file: archive)
    var links: [ino_t: String] = [:]
    try selected.write(to: writer, name: "item", links: &links)
    try writer.finishEncoding()
    guard let current = BindMountIdentity(source.path), source.matches(current.info) else {
      throw ComposeError("bind source for \(target) changed during copy")
    }
  }

  private func resolve(_ path: [String], in root: Entry, follow: Bool) throws -> Entry {
    var stack = [root]
    var pending = path[...]
    var links = 0
    let prefix = target.split(separator: "/").map(String.init)
    while let name = pending.popFirst() {
      guard let parent = stack.last, parent.kind == S_IFDIR else {
        throw ComposeError("copy source parent is not a directory on \(target)")
      }
      switch name {
      case ".": continue
      case "..":
        guard stack.count > 1 else { throw ComposeError("copy path leaves bind mount \(target)") }
        stack.removeLast()
      default:
        let child = try parent.child(name)
        guard let link = child.link, follow || !pending.isEmpty else {
          stack.append(child)
          continue
        }
        links += 1
        guard links <= 40 else { throw ComposeError("too many symbolic links on \(target)") }
        var parts = link.split(separator: "/").map(String.init)
        if link.hasPrefix("/") {
          guard parts.starts(with: prefix) else {
            throw ComposeError("symbolic link leaves bind mount \(target)")
          }
          stack = [root]
          parts.removeFirst(prefix.count)
        }
        if link.hasSuffix("/") { parts.append(".") }
        pending = (parts + pending)[...]
      }
    }
    return stack[stack.count - 1]
  }

  private struct Entry {
    let handle: FileHandle?
    let info: stat
    let link: String?
    var kind: mode_t { info.st_mode & S_IFMT }

    init(opening name: String, relativeTo parent: Int32) throws {
      var before = stat()
      guard fstatat(parent, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else {
        throw copyPathError("cannot inspect bind entry", name)
      }
      info = before
      switch before.st_mode & S_IFMT {
      case S_IFLNK:
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = bytes.withUnsafeMutableBytes { buffer in
          readlinkat(parent, name, buffer.baseAddress!, buffer.count)
        }
        guard count > 0, count < bytes.count,
          let value = String(validating: bytes.prefix(count), as: UTF8.self)
        else { throw ComposeError("cannot read symbolic link in bind mount: \(name)") }
        link = value
        handle = nil
      case S_IFREG, S_IFDIR:
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw copyPathError("cannot open bind entry", name) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var actual = stat()
        guard fstat(fd, &actual) == 0, actual.st_dev == before.st_dev,
          actual.st_ino == before.st_ino, actual.st_mode == before.st_mode
        else { throw ComposeError("bind entry changed during copy: \(name)") }
        link = nil
        handle = file
      default: throw ComposeError("unsupported file type in bind mount: \(name)")
      }
    }

    static func validName(_ name: String) -> Bool {
      !["", ".", ".."].contains(name) && !name.contains("/") && !name.utf8.contains(0)
    }

    func child(_ name: String) throws -> Entry {
      guard let handle, kind == S_IFDIR, Self.validName(name) else {
        throw ComposeError("invalid bind entry name")
      }
      let result = try Entry(opening: name, relativeTo: handle.fileDescriptor)
      guard result.info.st_dev == info.st_dev else {
        throw ComposeError("copy crosses a mounted filesystem at \(name)")
      }
      return result
    }

    func write(to writer: ArchiveWriter, name: String, links: inout [ino_t: String]) throws {
      let entry = WriteEntry()
      entry.path = name
      entry.permissions = info.st_mode & 0o777
      entry.modificationDate = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
      entry.owner = 0
      entry.group = 0
      entry.size = 0
      if let link {
        entry.fileType = .symbolicLink
        entry.symlinkTarget = link
        try writer.writeEntry(entry: entry, data: Data())
        return
      }
      guard let handle else { throw ComposeError("missing bind entry: \(name)") }
      if kind == S_IFDIR {
        entry.fileType = .directory
        try writer.writeEntry(entry: entry, data: Data())
        try forEachDirectoryEntry(handle.fileDescriptor, path: name) { childName in
          try child(childName).write(to: writer, name: name + "/" + childName, links: &links)
          return true
        }
      } else {
        entry.fileType = .regular
        if let first = links[info.st_ino] {
          entry.hardlink = first
          try writer.writeEntry(entry: entry, data: Data())
          return
        }
        if info.st_nlink > 1 { links[info.st_ino] = name }
        entry.size = info.st_size
        let transaction = writer.makeTransactionWriter()
        try transaction.writeHeader(entry: entry)
        var remaining = info.st_size
        while remaining > 0 {
          guard let chunk = try handle.read(upToCount: min(Int(remaining), 64 * 1024)),
            !chunk.isEmpty
          else { throw ComposeError("truncated bind entry: \(name)") }
          try chunk.withUnsafeBytes { try transaction.writeChunk(data: $0) }
          remaining -= off_t(chunk.count)
        }
        try transaction.finish()
      }
      var current = stat()
      guard fstat(handle.fileDescriptor, &current) == 0,
        info.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
        info.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
      else { throw ComposeError("bind entry changed during copy: \(name)") }
    }
  }
}
