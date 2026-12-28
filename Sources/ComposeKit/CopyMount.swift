import ContainerizationArchive
import ContainerizationEXT4
import Darwin
import Foundation

struct CopyMount {
  let cli: AppleCLI

  func export(
    _ mount: Value, target: String, in container: ContainerRecord, to archive: URL,
    parent: URL, label: String, remaining: [String], follow: Bool
  ) throws -> [String] {
    let unavailable = "cannot copy \(label): Apple export omits mounted path \(target)"
    guard case .string(let created) = container.raw["configuration"]["creationDate"],
      !created.isEmpty
    else { throw ComposeError("\(unavailable); container identity is unavailable") }
    let type = mount["type"]
    guard type.object.count == 1 else {
      throw ComposeError("\(unavailable); cannot verify this mount type")
    }
    if container.state == "stopped", let name = type["volume"]["name"].string {
      let (_, reader) = try snapshotVolume(
        name, mount: mount, parent: parent, unavailable: unavailable)
      try reader.export(archive: .init(archive.path))
      return remaining
    }
    if !type["virtiofs"].isNull {
      if try exportRuntimeFile(mount, target: target, in: container, to: archive) {
        guard remaining.isEmpty else { throw ComposeError("not a directory: \(target)") }
        return ["file"]
      }
      let source = try verifiedBind(
        mount, target: target, in: container, allowMirror: true, unavailable: unavailable)
      try BindCopy(source: source, target: target).export(remaining, follow: follow, to: archive)
      return ["item"]
    }
    throw ComposeError("\(unavailable); cannot read this mount from a \(container.state) guest")
  }

  func writableBind(
    _ mount: Value, target: String, in container: ContainerRecord
  ) throws -> BindCopy {
    guard container.state == "stopped",
      let created = container.raw["configuration"]["creationDate"].string,
      !created.isEmpty, mount["type"].object.count == 1, mount["type"]["virtiofs"] == .object([:]),
      case .array(let options) = mount["options"],
      options.isEmpty || options == [.string("rw")]
    else { throw ComposeError("mount at \(target) is not a writable directory bind") }
    let source = try verifiedBind(
      mount, target: target, in: container, allowMirror: false,
      unavailable: "cannot write mount at \(target)")
    let privateRoot = Project.runtimeDirectory.resolvingSymlinksInPath().path
    guard mount["source"].string == source.path, source.info.st_mode & S_IFMT == S_IFDIR,
      source.path != "/",
      source.path != privateRoot, !source.path.hasPrefix(privateRoot + "/"),
      !privateRoot.hasPrefix(source.path + "/")
    else { throw ComposeError("mount at \(target) is not a writable directory bind") }
    return BindCopy(source: source, target: target)
  }

  private func verifiedBind(
    _ mount: Value, target: String, in container: ContainerRecord, allowMirror: Bool,
    unavailable: String
  ) throws -> BindMountIdentity {
    guard let project = container.project, container.service != nil, container.configHash != nil,
      let path = mount["source"].string
    else { throw ComposeError("\(unavailable); no verified Compose file snapshot") }
    let directory = Project.runtimeFiles(project: project, id: container.id)
    let mirrored =
      allowMirror ? BindFileMirror.original(in: directory, target: target, mounted: path) : nil
    guard let source = mirrored ?? BindMountIdentity(path) else {
      throw ComposeError("\(unavailable); missing bind source")
    }
    let receipt = source.receipt(in: directory, target: target)
    guard let (proof, info) = try? readPrivateFile(receipt.location, writeProtected: false),
      info.st_mode & 0o777 == receipt.mode, proof == receipt.contents
    else { throw ComposeError("\(unavailable); bind source is unverified or has changed") }
    return source
  }

  struct Disk {
    let name: String
    let source: String
    let resource: Value
    let attributes: stat

    func verify(in cli: AppleCLI) throws {
      try Self.requireOffline(name, in: cli)
      let current = try CopyMount.openCopySource(source)
      defer { try? current.close() }
      var observed = stat()
      guard try cli.json(["volume", "inspect", "--", name]) == resource,
        fstat(current.fileDescriptor, &observed) == 0,
        attributes.st_dev == observed.st_dev, attributes.st_ino == observed.st_ino,
        attributes.st_size == observed.st_size,
        attributes.st_mtimespec.tv_sec == observed.st_mtimespec.tv_sec,
        attributes.st_mtimespec.tv_nsec == observed.st_mtimespec.tv_nsec,
        attributes.st_ctimespec.tv_sec == observed.st_ctimespec.tv_sec,
        attributes.st_ctimespec.tv_nsec == observed.st_ctimespec.tv_nsec
      else { throw ComposeError("native volume \(name) changed during copy") }
    }

    static func requireOffline(_ name: String, in cli: AppleCLI) throws {
      guard
        try !cli.inventory().contains(where: {
          $0.state != "stopped" && LaunchResources($0).volumes[name] != nil
        })
      else {
        throw ComposeError("native volume \(name) is attached to an active container")
      }
    }
  }

  func writableVolume(
    _ name: String, mount: Value, in container: ContainerRecord, parent: URL, path: [String]
  ) throws -> (disk: Disk, kind: String) {
    let invalid = "cannot write native volume \(name)"
    guard container.state == "stopped", let project = container.project,
      container.configHash != nil, container.service != nil,
      let created = container.raw["configuration"]["creationDate"].string.flatMap(containerDate),
      mount["type"].object.count == 1, case .array(let options) = mount["options"],
      options.isEmpty || options == ["rw"]
    else { throw ComposeError("\(invalid); expected a writable mount in a stopped service") }
    let (disk, reader) = try snapshotVolume(
      name, mount: mount, parent: parent, unavailable: invalid)
    let config = disk.resource.array.first?["configuration"] ?? .null
    let labels = config["labels"]
    guard labels[Label.project].string == project,
      labels[Label.volume].string != nil
        || !labels["com.apple.container.resource.anonymous"].isNull,
      let date = config["creationDate"].string.flatMap(containerDate), date <= created
    else { throw ComposeError("\(invalid); cannot verify project ownership or creation time") }
    var prefix = ""
    for (index, component) in path.enumerated() {
      prefix += "/" + component
      let inode: EXT4.Inode
      do {
        inode = try reader.stat(.init(prefix), followSymlinks: false).inode
      } catch EXT4.PathIOError.notFound where index == path.count - 1 {
        return (disk, "missing")
      } catch let error as EXT4.PathIOError {
        throw ComposeError("\(invalid); \(error)")
      }
      switch mode_t(inode.mode) & S_IFMT {
      case S_IFDIR: continue
      case S_IFREG where index == path.count - 1 && inode.linksCount == 1:
        return (disk, "file")
      default:
        throw ComposeError("\(invalid); missing directory, link or special file at \(prefix)")
      }
    }
    return (disk, "directory")
  }

  private func snapshotVolume(
    _ name: String, mount: Value, parent: URL, unavailable: String
  ) throws -> (Disk, EXT4.EXT4Reader) {
    let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    guard name.utf8.count <= 255, let first = name.first, letters.contains(first),
      name.allSatisfy({ (letters + "_.-").contains($0) }),
      mount["type"]["volume"]["format"].string == "ext4"
    else { throw ComposeError("\(unavailable); the native volume information is invalid") }
    let status = try cli.json(["system", "status", "--format", "json"])
    guard let root = status["paths"]["appRoot"].string, root.hasPrefix("/"),
      root.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }),
      let source = mount["source"].string,
      source
        == URL(fileURLWithPath: root, isDirectory: true)
        .appendingPathComponent("volumes/\(name)/volume.img").path
    else { throw ComposeError("\(unavailable); the native volume path is unverified") }
    let lookup = ["volume", "inspect", "--", name]
    let resource = try cli.json(lookup)
    guard resource.array.count == 1, let volume = resource.array.first,
      volume["id"].string == name, volume["configuration"]["name"].string == name,
      volume["configuration"]["driver"].string == "local",
      volume["configuration"]["format"].string == "ext4",
      volume["configuration"]["source"].string == source,
      !volume["configuration"]["creationDate"].isNull
    else { throw ComposeError("\(unavailable); the native volume identity is unverified") }

    try Disk.requireOffline(name, in: cli)
    let snapshot = parent.appendingPathComponent(UUID().uuidString + ".img")
    let handle = try Self.openCopySource(source)
    defer { try? handle.close() }
    var attributes = stat()
    guard fstat(handle.fileDescriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
      attributes.st_uid == geteuid(), attributes.st_nlink == 1
    else { throw ComposeError("\(unavailable); the native volume image is unverified") }
    let folder = open(parent.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
    guard folder >= 0 else { throw ComposeError("\(unavailable); cannot open the copy directory") }
    defer { close(folder) }
    guard
      fclonefileat(
        handle.fileDescriptor, folder, snapshot.lastPathComponent, UInt32(CLONE_NOOWNERCOPY))
        == 0
    else {
      throw ComposeError(
        "\(unavailable); cannot snapshot the native volume: \(String(cString: strerror(errno)))")
    }
    let disk = Disk(name: name, source: source, resource: resource, attributes: attributes)
    try disk.verify(in: cli)
    let reader = try EXT4.EXT4Reader(blockDevice: .init(snapshot.path))
    let superblock = reader.superBlock
    let validFileSystem: UInt16 = 1
    let needsJournalRecovery: UInt32 = 0x4
    guard superblock.state == validFileSystem,
      superblock.featureIncompat & needsJournalRecovery == 0
    else {
      throw ComposeError("\(unavailable); native volume \(name) requires filesystem recovery")
    }
    return (disk, reader)
  }

  private func exportRuntimeFile(
    _ mount: Value, target: String, in container: ContainerRecord, to archive: URL
  ) throws -> Bool {
    guard let project = container.project, container.service != nil, container.configHash != nil,
      let source = mount["source"].string, mount["options"].strings == ["ro"]
    else { return false }
    let directory = Project.runtimeFiles(project: project, id: container.id)
    let kinds =
      target == "/etc/hostname" ? ["configs", "secrets", "hostname"] : ["configs", "secrets"]
    for kind in kinds {
      let key = digest(kind + "/" + target)
      let location = stagedMountLocation(in: directory, key: key)
      guard location.path == source else { continue }
      let receiptLocation = directory.appendingPathComponent(key).appendingPathExtension("snapshot")
      guard let (contents, info) = try? readPrivateFile(location, writeProtected: true),
        let (receipt, receiptInfo) = try? readPrivateFile(receiptLocation, writeProtected: false),
        receiptInfo.st_mode & 0o777 == 0o600
      else { return false }
      let file = RuntimeFile(location: location, contents: contents, mode: info.st_mode & 0o777)
      let expected = RuntimeFileSnapshot(file, receiptLocation: receiptLocation).receipt.contents
      guard receipt == expected else { return false }
      let writer = try ArchiveWriter(format: .pax, filter: .none, file: archive)
      let entry = WriteEntry()
      entry.path = "file"
      entry.fileType = .regular
      entry.permissions = mode_t(file.mode)
      entry.modificationDate = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
      entry.owner = 0
      entry.group = 0
      entry.size = Int64(contents.count)
      try writer.writeEntry(entry: entry, data: contents)
      try writer.finishEncoding()
      return true
    }
    return false
  }

  private func readPrivateFile(_ path: URL, writeProtected: Bool) throws -> (Data, stat) {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard path.path.hasPrefix(home + "/"), let canonical = realpath(home, nil) else {
      throw ComposeError("cannot verify Compose runtime file location")
    }
    defer { free(canonical) }
    let handle = try Self.openCopySource(
      String(cString: canonical) + path.path.dropFirst(home.count))
    defer { try? handle.close() }
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1, !writeProtected || info.st_mode & 0o222 == 0
    else { throw ComposeError("invalid Compose file snapshot") }
    return (try handle.readToEnd() ?? Data(), info)
  }

  private static func openCopySource(_ path: String) throws -> FileHandle {
    let parts = path.split(separator: "/")
    guard path.hasPrefix("/"), !path.contains("\0"),
      parts.allSatisfy({ $0 != "." && $0 != ".." }), let leaf = parts.last
    else { throw ComposeError("cannot open the stopped mount source") }
    let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    var current = open("/", flags | O_DIRECTORY)
    defer { if current >= 0 { close(current) } }
    guard current >= 0 else {
      throw ComposeError("cannot open the stopped mount source")
    }
    for part in parts.dropLast() {
      let next = openat(current, String(part), flags | O_DIRECTORY)
      guard next >= 0 else { throw ComposeError("cannot open the stopped mount source") }
      close(current)
      current = next
    }
    let fd = openat(current, String(leaf), flags)
    guard fd >= 0 else { throw ComposeError("cannot open the stopped mount source") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }
}
