import ContainerizationArchive
import Darwin
import Foundation

struct PathCopy {
  private static func volumeContents(_ target: String, from image: URL) throws -> CopyArchive? {
    let contents = try ExportedCopy(
      image, source: CopyLocation(target), label: target, mounts: [], followLink: true,
      allowMissing: true)
    guard contents.exists else { return nil }
    guard contents.directory else {
      throw ComposeError("cannot mount a volume over file '\(target)' in the image")
    }
    return CopyArchive(exported: contents)
  }

  static func stageBindContents(_ target: String, from image: URL, in directory: URL, scratch: URL)
    throws -> URL?
  {
    guard let archive = try volumeContents(target, from: image) else { return nil }
    let output = scratch.appendingPathComponent("bind.tar")
    defer { try? FileManager.default.removeItem(at: output) }
    _ = try archive.write(to: output, name: "contents", preserveOwner: false, destination: .host)
    try hostTar(
      [
        "-xkpf", output.path, "--no-same-owner", "--no-fflags", "--no-xattrs", "--no-acls",
        "--no-mac-metadata",
      ], in: directory.path, error: "cannot stage bind volume at \(target)")
    return directory.appendingPathComponent("contents", isDirectory: true)
  }

  static func writeVolumeContents(_ target: String, from image: URL, to output: URL) throws -> Bool
  {
    guard let archive = try volumeContents(target, from: image) else { return false }
    let links = try archive.write(to: output, name: ".", preserveOwner: true, destination: .volume)
    try Data(links.utf8).write(to: output.appendingPathExtension("links"))
    return true
  }

  let engine: Engine
  private var cli: AppleCLI { engine.cli }
  let preserveOwner: Bool
  let followLink: Bool

  private enum Upload {
    case stream(GuestCopyTools)
    case archive(GuestCopyTools, parent: String, name: String)
    case file(CopyArchive.RegularFile, destination: String)
    case bind(BindCopy.Upload)
    case disk(CopyMount.Disk, VolumeHelper, parent: String, name: String)
  }

  func upload(_ local: String?, to remote: String, in containers: [ContainerRecord]) throws {
    let source = CopyLocation(local ?? ".")
    let destination = CopyLocation(remote)
    for container in containers where !container.running {
      guard container.state == "stopped",
        container.raw["configuration"]["mounts"].array.contains(where: {
          !$0["type"]["virtiofs"].isNull
            || $0["type"]["volume"]["name"].string != nil
        })
      else {
        throw ComposeError(
          "copy into \(container.id):\(remote) requires a running container or a supported writable mount"
        )
      }
    }
    if cli.dryRun {
      for container in containers {
        if container.running {
          try cli.run(["exec", container.id, "tar", "-xf", "archive.tar"])
        } else {
          try cli.run(["export", "--output", "rootfs.tar", "--", container.id])
        }
      }
      return
    }

    try withCopyDirectory { directory in
      let input = directory.appendingPathComponent("source.tar")
      let archive: CopyArchive
      if let local {
        let dereference = followLink || source.assertsDirectory
        let fileType = try localCopyType(source.path, followLink: dereference)
        if source.assertsDirectory && fileType != .directory {
          throw ComposeError("copy source must be a directory: \(local)")
        }
        try hostTar(
          [
            dereference ? "-cHf" : "-cf", input.path, "--no-mac-metadata", "-C", source.parent,
            "--", "./" + source.name,
          ],
          error: "could not archive \(local)")
        archive = try CopyArchive(input)
      } else {
        archive = CopyArchive(stream: input)
      }
      let destinations = try containers.map { container -> Upload in
        let label = "\(container.id):\(remote)"
        if !container.running {
          do {
            let snapshot = directory.appendingPathComponent("rootfs.tar")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let mounts = try exportRoot(of: container, to: snapshot)
            let (mount, remaining) = try ExportedCopy.uploadMount(
              in: snapshot, destination: destination, mounts: mounts, label: label)
            let copier = CopyMount(cli: cli)
            if let name = mount.raw["type"]["volume"]["name"].string {
              let (disk, kind) = try copier.writableVolume(
                name, mount: mount.raw, in: container, parent: directory, path: remaining)
              if local == nil, kind != "directory" {
                throw ComposeError("copy destination must be a directory: \(label)")
              }
              let suffix = destination.assertsDirectory ? "/" : ""
              let relative = CopyLocation("/" + remaining.joined(separator: "/") + suffix)
              let target = try relative.target(
                kind: kind, sourceName: source.name, directory: archive.directory, label: label)
              let helper = try VolumeHelper(name, in: engine, allowPull: false)
              return .disk(disk, helper, parent: target.parent, name: target.name)
            }
            let bind = try copier.writableBind(
              mount.raw, target: mount.target, in: container)
            return .bind(
              try bind.upload(
                remaining, sourceName: local.map { _ in source.name },
                directoryRequired: destination.assertsDirectory && !archive.directory))
          } catch {
            throw ComposeError(
              "copy into \(label) requires a running container or a verified writable mount: \(error.localizedDescription)"
            )
          }
        }
        if local == nil {
          let guest = try GuestCopyTools.locate(
            in: container, cli: cli, destination: destination.path, preserveOwner: false)
          guard guest.kind == "directory" else {
            throw ComposeError("copy destination must be a directory: \(label)")
          }
          return .stream(guest.tools)
        }
        do {
          let guest = try GuestCopyTools.locate(
            in: container, cli: cli, destination: destination.path, preserveOwner: preserveOwner)
          let target = try destination.target(
            kind: guest.kind, sourceName: source.name, directory: archive.directory, label: label)
          return .archive(guest.tools, parent: target.parent, name: target.name)
        } catch let missing as GuestCopyTools.Unavailable {
          do {
            let file = try archive.regularFile(in: directory, preserveOwner: preserveOwner)
            let snapshot = directory.appendingPathComponent("rootfs.tar")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let mounts = try exportRoot(of: container, to: snapshot)
            let path = try ExportedCopy.uploadPath(
              in: snapshot, destination: destination, sourceName: source.name, mounts: mounts,
              file: file, label: label)
            return .file(file, destination: path)
          } catch {
            throw ComposeError("\(missing.localizedDescription). \(error.localizedDescription)")
          }
        }
      }
      for (container, upload) in zip(containers, destinations) {
        let label = "\(container.id):\(remote)"
        switch upload {
        case .stream(let tools):
          try tools.validateDirectory(destination.path, label: label, cli: cli)
        case .archive(let tools, let parent, _):
          try tools.validateDirectory(parent, label: label, cli: cli)
        default: break
        }
      }
      if local == nil { try spoolCopyInput(FileHandle.standardInput, to: input) }
      let ownership = preserveOwner ? "--numeric-owner" : "--no-same-owner"
      var stagedBinds: [String: BindCopy.Stage] = [:]
      for upload in destinations {
        guard case .bind(let target) = upload else { continue }
        let staging =
          try stagedBinds[target.key]
          ?? archive.stageBind(target, in: directory, preserveOwner: preserveOwner)
        try target.prepare(staging)
        stagedBinds[target.key] = staging
      }
      for (container, upload) in zip(containers, destinations) {
        if case .bind(let target) = upload {
          try verifyExportContainer(container)
          if let staging = stagedBinds.removeValue(forKey: target.key) {
            try target.install(staging)
          }
        }
      }
      var installedDisks = Set<[String]>()
      for (container, upload) in zip(containers, destinations) {
        switch upload {
        case .bind: continue
        case .stream(let tools):
          try extract(
            input, in: container, tools: tools, parent: destination.path, stream: true,
            ownership: ownership, label: "\(container.id):\(remote)")
        case .disk(let disk, let helper, let parent, let name):
          guard installedDisks.insert([disk.name, parent, name]).inserted else { continue }
          let input = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
          try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
          try prepare(archive, name: name, in: input)
          try helper.run(
            input: input, script: Self.extractOnDisk,
            arguments: [parent, ownership]
          ) { output in
            guard output["source"].string == disk.source else {
              throw ComposeError("volume \(disk.name) was replaced during copy")
            }
            try verifyExportContainer(container)
            try disk.verify(in: cli)
          }
        case .file(let file, let path):
          try verifyExportContainer(container)
          if file.permissions != 0o644 || path.contains(":") || file.url.path.contains(":") {
            _ = try cli.capture([
              NativeCommand.cp.rawValue, container.id, file.url.path, path,
              String(file.permissions),
            ])
          } else {
            _ = try cli.capture(["cp", file.url.path, "\(container.id):\(path)"])
          }
        case .archive(let tools, let parent, let name):
          let label = "\(container.id):\(remote)"
          let transfer = directory.appendingPathComponent("upload.tar")
          try prepare(archive, name: name, in: directory)
          try hostTar(
            [
              "-cf", transfer.path, "--format", "gnutar", "-C", directory.path, "--", "payload.tar",
              "members.sh",
            ],
            error: "could not prepare tar archive for \(label)")
          try extract(
            transfer, in: container, tools: tools, parent: parent, stream: false,
            ownership: ownership, label: label)
        }
      }
    }
  }

  private func extract(
    _ archive: URL, in container: ContainerRecord, tools: GuestCopyTools,
    parent: String, stream: Bool, ownership: String, label: String
  ) throws {
    try cli.withGuestCopyArchive(archive, in: container, tools: tools) { staged in
      let input = try staged == nil ? FileHandle(forReadingFrom: archive) : nil
      defer { try? input?.close() }
      let size = try input?.seekToEnd()
      try input?.seek(toOffset: 0)
      var command = tools.command
      if input != nil { command.insert("--interactive", at: 1) }
      let child = try cli.process(
        command + [
          "sh", "-c", Self.extractInGuest, tools.busybox ?? "compose-cp",
          parent, ownership, staged ?? "", stream ? "stream" : "path", size.map(String.init) ?? "",
          "compose-cp-\(UUID().uuidString.lowercased())",
        ])
      child.standardInput = input ?? FileHandle.nullDevice
      try runCopyProcess(child, error: "could not extract tar archive into \(label)")
    }
  }

  private func prepare(_ archive: CopyArchive, name: String, in directory: URL) throws {
    let payload = directory.appendingPathComponent("payload.tar")
    let manifest = directory.appendingPathComponent("members.sh")
    let members = try archive.write(
      to: payload, name: name, preserveOwner: preserveOwner, destination: .guest)
    try members.write(to: manifest, atomically: true, encoding: .utf8)
  }

  private func exportRoot(of container: ContainerRecord, to file: URL) throws -> [ExportedCopy
    .Mount]
  {
    let mounts = try ExportedCopy.mounts(in: container)
    try verifyExportContainer(container)
    do {
      _ = try cli.capture(
        ["export", "--output", file.path, "--", container.id], discardOutput: true)
    } catch let error as ComposeError {
      throw ComposeError(
        "could not export \(container.state) container \(container.id): \(error.localizedDescription)",
        code: error.code)
    }
    try verifyExportContainer(container)
    return mounts
  }

  func download(_ remote: String, in container: ContainerRecord, to local: String?) throws {
    let source = CopyLocation(remote)
    let label = "\(container.id):\(remote)"
    let exec = ["exec", "--user", "0:0", container.id]
    func guestArchive(busybox: String? = nil) -> [String] {
      exec + (busybox.map { [$0] } ?? []) + [
        "sh", "-c", Self.archiveInGuest, busybox ?? "compose-cp",
        source.parent, "./" + source.name, followLink ? "follow" : "keep",
        source.assertsDirectory ? "directory" : "",
      ]
    }
    func archiveRunningGuest(to input: URL) throws -> Bool {
      if try archiveInGuest(guestArchive(), executable: "sh", to: input, label: label) {
        return true
      }
      let required = ["sh", "tar"] + (followLink || source.assertsDirectory ? ["readlink"] : [])
      guard let busybox = cli.busybox(in: container, using: exec, requiring: required) else {
        return false
      }
      return try archiveInGuest(
        guestArchive(busybox: busybox), executable: busybox, to: input, label: label)
    }
    let export = ["export", "--output"]
    if cli.dryRun {
      try cli.run(container.running ? guestArchive() : export + ["rootfs.tar", "--", container.id])
      return
    }

    try withCopyDirectory { directory in
      let input = directory.appendingPathComponent("source.tar")
      let output = directory.appendingPathComponent("download.tar")
      let archive: CopyArchive
      if try container.running && archiveRunningGuest(to: input) {
        archive = try CopyArchive(input)
      } else {
        let mounts = try exportRoot(of: container, to: input)
        do {
          archive = try CopyArchive(
            rootfs: input, source: source, label: label, mounts: mounts, followLink: followLink,
            allowMountedSource: true)
        } catch let crossing as ExportedCopy.MountCrossing {
          guard let mount = mounts.first(where: { $0.target == crossing.target }),
            !mount.raw.isNull
          else { throw crossing.diagnostic }
          let mounted = directory.appendingPathComponent("mount.tar")
          let path = try CopyMount(cli: cli).export(
            mount.raw, target: mount.target, in: container, to: mounted,
            parent: directory, label: label, remaining: crossing.remaining,
            follow: followLink || source.assertsDirectory)
          try verifyExportContainer(container)
          archive = try CopyArchive(
            rootfs: mounted,
            source: CopyLocation("/" + path.joined(separator: "/")),
            label: label, mounts: [], followLink: followLink,
            assertsDirectory: source.assertsDirectory, mountRoot: crossing.path)
        }
      }

      guard let local else {
        _ = try archive.write(
          to: output, name: source.name, preserveOwner: true, destination: .host)
        let archiveFile = try FileHandle(forReadingFrom: output)
        defer { try? archiveFile.close() }
        while let chunk = try archiveFile.read(upToCount: 64 * 1024), !chunk.isEmpty {
          try FileHandle.standardOutput.write(contentsOf: chunk)
        }
        return
      }
      let destination = CopyLocation(local)
      let kind = try localCopyType(destination.path)
      let target = try destination.target(
        kind: kind.rawValue, sourceName: source.name, directory: archive.directory, label: local)
      _ = try archive.write(
        to: output, name: target.name, preserveOwner: preserveOwner, destination: .host)
      try hostTar(
        [
          "-xpf", output.path, "--safe-writes", "--no-acls", "--no-fflags", "--no-xattrs",
          "--no-mac-metadata", "--numeric-owner",
          preserveOwner ? "--same-owner" : "--no-same-owner",
        ],
        in: target.parent, error: "could not extract tar archive into \(local)")
    }
  }

  private func archiveInGuest(_ args: [String], executable: String, to input: URL, label: String)
    throws -> Bool
  {
    let diagnostic = input.deletingLastPathComponent().appendingPathComponent("guest-stderr")
    let child = try cli.process(args)
    child.standardInput = FileHandle.nullDevice
    let archiveFile = try openCopySpool(input)
    let errorFile = try openCopySpool(diagnostic)
    defer { try? FileManager.default.removeItem(at: diagnostic) }
    child.standardOutput = archiveFile
    child.standardError = errorFile
    try child.run()
    child.waitUntilExit()
    try archiveFile.close()
    try errorFile.close()

    let stderr = try FileHandle(forReadingFrom: diagnostic)
    defer { try? stderr.close() }
    let data = try stderr.read(upToCount: 64 * 1024) ?? Data()
    let code = cli.terminationCode(child)
    if code == 0 {
      try FileHandle.standardError.write(contentsOf: data)
      return true
    }
    let message = String(decoding: data, as: UTF8.self)
    let headline = message.split(separator: "\n").first
    if (code == 1 && AppleCLI.missingExecutable(executable, in: message))
      || (code == 127
        && (headline == "compose-cp: guest tar is unavailable"
          || headline == "compose-cp: guest readlink is unavailable"))
    {
      try FileManager.default.removeItem(at: input)
      return false
    }
    let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
    let reason = detail.isEmpty ? "" : ": \(detail)"
    throw ComposeError("could not archive \(label)\(reason)", code: code)
  }

  private func verifyExportContainer(_ original: ContainerRecord) throws {
    guard let record = try cli.inventory().first(where: { $0.id == original.id }),
      record.isSameContainer(as: original), record.state == original.state,
      record.raw["configuration"] == original.raw["configuration"],
      record.raw["status"]["startedDate"] == original.raw["status"]["startedDate"]
    else {
      throw ComposeError("container \(original.id) changed during copy; retry compose cp")
    }
  }

  private static let archiveInGuest = #"""
    requireTool() {
      if ! command -v "$1" >/dev/null 2>&1; then
        printf 'compose-cp: guest %s is unavailable\n' "$1" >&2
        exit 127
      fi
    }
    if [ "$0" = compose-cp ]; then
      requireTool tar
    else
      readlink() { "$0" readlink "$@"; }
    fi
    cd -P -- "$1" || exit
    source=$2
    if [ "$4" = directory ] && [ ! -d "$source" ]; then
      printf 'copy source must be a directory: %s\n' "$source" >&2
      exit 1
    fi
    if [ -L "$source" ] && { [ "$3" = follow ] || [ "$4" = directory ]; }; then
      requireTool readlink
      suffix=$(readlink -fn -- "$source" && printf .) || exit
      source=${suffix%?}
      if [ "$source" = / ]; then
        cd / || exit
        source=.
      else
        cd -P -- "${source%/*}/" || exit
        source=./${source##*/}
      fi
    fi
    if [ "$0" = compose-cp ]; then
      set -- tar
    else
      set -- "$0" tar
    fi
    exec "$@" -cf - -- "$source"
    """#

  private static let extractInGuest =
    "cd / || exit\n" + GuestCopyTools.enterDirectory + "\n"
      + #"""
      if [ "$0" != compose-cp ]; then
        tar() { "$0" tar "$@"; }
        chown() { "$0" chown "$@"; }
        mkdir() { "$0" mkdir "$@"; }
        rm() { "$0" rm "$@"; }
        cat() { "$0" cat "$@"; }
        wc() { "$0" wc "$@"; }
      fi
      archive=$3
      if [ -z "$archive" ]; then
        stage=./$6
        mkdir -m 700 -- "$stage" || exit
        cleanup() {
          status=$?
          trap - EXIT
          rm -r -- "$stage" || exit 1
          exit "$status"
        }
        trap cleanup EXIT
        trap 'exit 1' HUP INT TERM
        archive=$stage/archive.tar
        (umask 077; set -C; cat >"$archive") || exit
        received=$(wc -c <"$archive") || exit
        if [ ! "$received" -eq "$5" ]; then
          printf 'incomplete archive received from host\n' >&2
          exit 1
        fi
      else
        stage=${archive%/*}
      fi
      if [ "$4" = stream ]; then
        tar -xf "$archive" "$2"
        exit
      fi
      tar -xf "$archive" --no-same-owner -C "$stage" || exit
      """# + "\n" + extractPayload

  private static let extractOnDisk =
    "stage=/input\ncd /output || exit\n" + GuestCopyTools.enterDirectory + "\n" + extractPayload

  private static let extractPayload = #"""
    check_member() {
      if [ "$stage" = /input ] && { [ -L "$2" ] || { [ -f "$2" ] && [ "$(stat -c %h "$2")" != 1 ]; }; }; then
        printf 'refusing to replace a link on the volume: %s\n' "$2" >&2
        exit 1
      fi
      if [ -L "$2" ] && { [ "$1" = directory ] || [ "$3" = root ]; }; then
        printf 'refusing to copy over a symbolic link: %s\n' "$2" >&2
        exit 1
      fi
      if [ ! -e "$2" ] || [ -L "$2" ]; then return; fi
      if [ "$1" = directory ] && [ -d "$2" ]; then return; fi
      if [ "$1" = file ] && [ -f "$2" ]; then return; fi
      printf 'incompatible copy destination: %s\n' "$2" >&2
      exit 1
    }
    phase=check
    . "$stage/members.sh"
    EXTRACT_UNSAFE_SYMLINKS=1 tar -xf "$stage/payload.tar" "$2" || exit
    phase=owners
    . "$stage/members.sh"
    """#
}

private enum CopyFileType: String {
  case directory, file, link, other, missing
}

private struct CopyLocation {
  let path: String
  let parent: String
  let name: String
  let assertsDirectory: Bool

  init(_ path: String) {
    var trimmed = path
    while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
    self.path = trimmed
    assertsDirectory = path.hasSuffix("/") || trimmed == "." || trimmed.hasSuffix("/.")
    if trimmed == "/" || trimmed == ".." || trimmed.hasSuffix("/..") {
      parent = trimmed
      name = "."
    } else if let slash = trimmed.lastIndex(of: "/") {
      parent = String(trimmed[...slash])
      name = String(trimmed[trimmed.index(after: slash)...])
    } else {
      parent = "."
      name = trimmed
    }
  }

  func target(kind: String, sourceName: String, directory: Bool, label: String) throws
    -> (parent: String, name: String)
  {
    switch CopyFileType(rawValue: kind) {
    case .directory:
      return (path, sourceName)
    case .file where !directory && !assertsDirectory, .missing where directory || !assertsDirectory:
      return (parent, name)
    case .link:
      throw ComposeError("refusing to copy over a symbolic link: \(label)")
    default:
      throw ComposeError("incompatible copy destination: \(label)")
    }
  }
}

private struct CopyArchive {
  private enum Contents {
    case archive(URL)
    case export(ExportedCopy)
  }

  private let contents: Contents
  let root: [String]
  let directory: Bool

  init(stream: URL) {
    contents = .archive(stream)
    root = []
    directory = true
  }

  init(_ file: URL) throws {
    contents = .archive(file)
    let reader = try Self.reader(file)
    var entries = reader.makeStreamingIterator()
    guard let (entry, _) = entries.next(), let path = entry.path else {
      try reader.throwIfStreamFailed()
      throw ComposeError("copy archive has no source entry")
    }
    root = try Self.components(path)
    guard root.count <= 1 else { throw ComposeError("invalid copy archive root: \(path)") }
    directory = entry.fileType == .directory
  }

  init(
    rootfs: URL, source: CopyLocation, label: String, mounts: [ExportedCopy.Mount],
    followLink: Bool, allowMountedSource: Bool = false, assertsDirectory: Bool? = nil,
    mountRoot: [String]? = nil
  ) throws {
    let exported = try ExportedCopy(
      rootfs, source: source, label: label, mounts: mounts, followLink: followLink,
      allowMountedSource: allowMountedSource, assertsDirectory: assertsDirectory,
      mountRoot: mountRoot)
    self.init(exported: exported)
  }

  init(exported: ExportedCopy) {
    contents = .export(exported)
    root = exported.root
    directory = exported.directory
  }

  struct RegularFile {
    let url: URL
    let permissions: mode_t
    let owner: uid_t
    let group: gid_t
  }

  func regularFile(in directory: URL, preserveOwner: Bool) throws -> RegularFile {
    guard case .archive(let file) = contents else { throw ComposeError("expected a local archive") }
    let reader = try Self.reader(file)
    var entries = reader.makeStreamingIterator()
    guard let (entry, data) = entries.next(), entry.fileType == .regular, entry.hardlink == nil,
      let owner = entry.owner, let group = entry.group
    else { throw ComposeError("Apple's file transfer needs a regular source file") }
    let url = directory.appendingPathComponent(UUID().uuidString)
    let handle = try openCopySpool(url)
    defer { try? handle.close() }
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var total: Int64 = 0
    while true {
      let count = buffer.withUnsafeMutableBufferPointer {
        data.read($0.baseAddress!, maxLength: $0.count)
      }
      guard count >= 0 else { throw ComposeError("could not read archived file") }
      if count == 0 { break }
      try handle.write(contentsOf: buffer.prefix(count))
      total += Int64(count)
    }
    guard total == entry.size, entries.next() == nil else {
      throw ComposeError("expected exactly one complete regular file")
    }
    try reader.throwIfStreamFailed()
    return RegularFile(
      url: url, permissions: entry.permissions & 0o777, owner: preserveOwner ? owner : 0,
      group: preserveOwner ? group : 0)
  }

  func stageBind(_ target: BindCopy.Upload, in directory: URL, preserveOwner: Bool) throws
    -> BindCopy.Stage
  {
    let staging = try BindCopy.Stage(for: target, in: directory)
    let payload = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("tar")
    defer { try? FileManager.default.removeItem(at: payload) }
    _ = try write(
      to: payload, name: target.name ?? ".", preserveOwner: false, destination: .host,
      bind: (try bindDirectories(preserveOwner: preserveOwner), { try staging.record($0) }))
    try extractHostTar(
      [
        "-xkpf", payload.path, "--no-same-owner", "--no-fflags", "--no-xattrs", "--no-acls",
        "--no-mac-metadata",
      ], in: staging.directory.path, fd: staging.handle.fileDescriptor,
      error: "could not stage bind archive at \(target.bind.target)")
    return staging
  }

  private func bindDirectories(preserveOwner: Bool) throws -> [WriteEntry] {
    guard case .archive(let file) = contents else { throw ComposeError("expected a local archive") }
    let reader = try Self.reader(file)
    var directories: [[String]: (permissions: mode_t, date: Date?)] = [:]
    var explicit = Set<[String]>()
    let inferredDate = Date()
    for (entry, _) in reader.makeStreamingIterator() {
      guard let path = entry.path, path.utf8.count < PATH_MAX else {
        throw ComposeError("invalid bind archive entry name")
      }
      if preserveOwner && (entry.owner != 0 || entry.group != 0) {
        throw ComposeError(
          "Apple directory binds can preserve only guest ownership 0:0 with --archive: \(path)")
      }
      var parts = try Self.components(path)
      guard parts.starts(with: root) else {
        throw ComposeError("invalid copy archive member: \(path)")
      }
      if entry.fileType == .directory && entry.hardlink == nil {
        guard explicit.insert(parts).inserted else {
          throw ComposeError("invalid copy archive member: \(path)")
        }
        directories[parts] = (entry.permissions, entry.modificationDate)
      }
      while parts.count > root.count {
        parts.removeLast()
        if directories[parts] != nil { break }
        directories[parts] = (0o755, inferredDate)
      }
    }
    try reader.throwIfStreamFailed()
    return directories.sorted {
      let (lhs, rhs) = ($0.key, $1.key)
      return lhs.count == rhs.count ? lhs.lexicographicallyPrecedes(rhs) : lhs.count < rhs.count
    }.map { parts, metadata in
      let entry = WriteEntry()
      entry.path = parts.isEmpty ? "." : parts.joined(separator: "/")
      entry.fileType = .directory
      entry.permissions = metadata.permissions
      entry.modificationDate = metadata.date
      return entry
    }
  }

  enum Destination { case host, guest, volume }

  func write(
    to output: URL, name: String, preserveOwner: Bool, destination: Destination,
    bind: (directories: [WriteEntry], include: (WriteEntry) throws -> Bool)? = nil
  ) throws -> String {
    let writer = try ArchiveWriter(
      format: destination == .host ? .pax : .gnutar, filter: .none, file: output)
    let transaction = writer.makeTransactionWriter()
    var kinds: [[String]: URLFileResourceType] = [:]
    var checks = ""
    var owners = ""
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    func writeEntry(_ original: WriteEntry, _ payload: ArchiveEntryReader?) throws {
      guard let path = original.path else { throw ComposeError("copy archive entry has no name") }
      let components = try Self.components(path)
      if root.isEmpty && kinds.isEmpty && !components.isEmpty { kinds[[]] = .directory }
      guard components.starts(with: root), kinds[components] == nil,
        components == root || kinds[Array(components.dropLast())] == .directory
      else { throw ComposeError("invalid copy archive member: \(path)") }

      let entry = WriteEntry()
      let member = renamed(components, as: name)
      entry.path = member
      entry.permissions = original.permissions & (destination == .volume ? 0o7777 : 0o777)
      entry.modificationDate = original.modificationDate
      entry.fileType = original.fileType
      entry.size = original.size
      if preserveOwner {
        guard let owner = original.owner, let group = original.group,
          owner != uid_t.max, group != gid_t.max
        else { throw ComposeError("invalid numeric ownership in copy archive: \(path)") }
        entry.owner = owner
        entry.group = group
        if destination == .guest {
          owners += "chown -h \(owner):\(group) \(Self.quoteMember(member)) || exit\n"
        } else if destination == .volume && original.fileType == .symbolicLink {
          owners += "\(owner):\(group)\0\(member)\0"
        }
      }
      if let link = original.hardlink {
        let target = try Self.components(link)
        guard target.starts(with: root), kinds[target] == .regular else {
          throw ComposeError("invalid hard link in copy archive: \(path)")
        }
        entry.hardlink = renamed(target, as: name)
        entry.fileType = .regular
        entry.size = 0
      } else {
        switch entry.fileType {
        case .directory:
          entry.size = 0
        case .symbolicLink:
          guard let target = original.symlinkTarget else {
            throw ComposeError("invalid symbolic link in copy archive: \(path)")
          }
          entry.symlinkTarget = target
          entry.size = 0
        case .regular:
          break
        default:
          throw ComposeError("unsupported copy archive entry: \(path)")
        }
      }
      if destination == .guest {
        let kind = entry.fileType == .directory ? "directory" : "file"
        let depth = components == root ? "root" : "child"
        checks += "check_member \(kind) \(Self.quoteMember(member)) \(depth)\n"
      }
      kinds[components] = entry.fileType
      if let bind, try !bind.include(entry) { return }
      try transaction.writeHeader(entry: entry)
      var total: Int64 = 0
      if entry.fileType == .regular && entry.hardlink == nil {
        guard let payload else { throw ComposeError("missing archived file: \(path)") }
        while true {
          let count = buffer.withUnsafeMutableBufferPointer {
            payload.read($0.baseAddress!, maxLength: $0.count)
          }
          guard count >= 0 else { throw ComposeError("could not read archived file: \(path)") }
          if count == 0 { break }
          total += Int64(count)
          try buffer.withUnsafeBytes {
            try transaction.writeChunk(data: UnsafeRawBufferPointer(rebasing: $0[..<count]))
          }
        }
        guard total == entry.size else {
          throw ComposeError("incomplete archived file: \(path)")
        }
      }
      try transaction.finish()
    }
    switch contents {
    case .archive(let file):
      if let bind {
        for directory in bind.directories { try writeEntry(directory, nil) }
      }
      let reader = try Self.reader(file)
      for (entry, payload) in reader.makeStreamingIterator() {
        if bind != nil, entry.fileType == .directory, entry.hardlink == nil { continue }
        try writeEntry(entry, payload)
      }
      try reader.throwIfStreamFailed()
    case .export(let exported):
      try exported.forEachEntry(writeEntry)
    }
    guard kinds[root] != nil else { throw ComposeError("copy archive has no source entry") }
    try writer.finishEncoding()
    if destination == .volume { return owners }
    return "case $phase in\ncheck)\n\(checks);;\nowners)\n\(owners);;\nesac\n"
  }

  private static func quoteMember(_ path: String) -> String {
    "'./" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  private func renamed(_ components: [String], as name: String) -> String {
    ([name] + components.dropFirst(root.count)).joined(separator: "/")
  }

  fileprivate static func components(_ path: String) throws -> [String] {
    let elements = path.split(separator: "/")
    guard !path.hasPrefix("/"), !elements.contains("..") else {
      throw ComposeError("unsafe copy archive path: \(path)")
    }
    return elements.filter { $0 != "." }.map(String.init)
  }

  fileprivate static func reader(_ file: URL) throws -> ArchiveReader {
    try ArchiveReader(format: .pax, filter: .none, file: file)
  }
}

private struct ExportedCopy {
  typealias Path = [String]

  struct Mount {
    let target: String
    var raw: Value = .null
  }

  struct MountCrossing: Error {
    let path: Path
    let remaining: Path
    let label: String

    var target: String { "/" + path.joined(separator: "/") }
    var diagnostic: ComposeError {
      ComposeError("cannot copy \(label): Apple export omits mounted path \(target)")
    }
  }

  var exists: Bool { entries[root] != nil || root.isEmpty }
  let root: Path
  let directory: Bool
  private let file: URL
  private let entries: [Path: WriteEntry]
  private let blocked: Set<Path>

  static func mounts(in container: ContainerRecord) throws -> [Mount] {
    let config = container.raw["configuration"]
    let invalid = ComposeError(
      "missing or invalid mount information for container \(container.id)")
    guard case .array(let mounts) = config["mounts"] else { throw invalid }
    for name in ["publishedSockets", "maskedPaths"] {
      switch config[name] {
      case .null, .array: break
      default: throw invalid
      }
    }
    var paths = ["/dev", "/proc", "/sys"]
    var volumes: [Mount] = []
    if config["ssh"].bool == true { paths.append("/var/host-services/ssh-auth.sock") }
    for mount in mounts {
      guard case .string(let path) = mount["destination"], path.hasPrefix("/"), !path.contains("\0")
      else { throw invalid }
      volumes.append(Mount(target: path, raw: mount))
    }
    for value in config["publishedSockets"].array.map({ $0["containerPath"] })
      + config["maskedPaths"].array
    {
      guard case .string(let path) = value, path.hasPrefix("/"), !path.contains("\0") else {
        throw invalid
      }
      paths.append(path)
    }
    return volumes + paths.map { Mount(target: $0) }
  }

  init(
    _ file: URL, source: CopyLocation, label: String, mounts: [Mount], followLink: Bool,
    allowMissing: Bool = false, allowMountedSource: Bool = false, assertsDirectory: Bool? = nil,
    mountRoot: Path? = nil
  ) throws {
    self.file = file
    (entries, blocked) = try Self.index(
      file, mounts: mounts, mounted: mountRoot != nil, label: label)
    let directoryRequired = assertsDirectory ?? source.assertsDirectory
    do {
      root = try Self.resolve(
        Self.split(source.path), entries: entries, blocked: blocked,
        followLink: followLink || directoryRequired, allowMissing: allowMissing, label: label,
        mountRoot: mountRoot)
    } catch let crossing as MountCrossing {
      guard allowMountedSource,
        let index = mounts.firstIndex(where: { $0.target == crossing.target && !$0.raw.isNull }),
        !crossing.path.isEmpty
      else { throw crossing.diagnostic }
      for other in mounts.indices where other != index {
        do {
          _ = try Self.resolve(
            Self.split(mounts[other].target), entries: entries, blocked: [crossing.path],
            followLink: true, allowMissing: true, label: label)
        } catch let nested as MountCrossing {
          throw ComposeError(
            "\(nested.diagnostic.localizedDescription); another mount or mask overlaps it")
        }
      }
      throw crossing
    }
    directory = entries[root]?.fileType == .directory || root.isEmpty
    if directoryRequired && !directory {
      throw ComposeError("copy source must be a directory: \(label)")
    }
    if let mount = blocked.filter({ $0.starts(with: root) }).min(by: {
      $0.lexicographicallyPrecedes($1)
    }) {
      throw MountCrossing(path: mount, remaining: [], label: label).diagnostic
    }
  }

  private static func index(_ file: URL, mounts: [Mount], mounted: Bool, label: String) throws
    -> ([Path: WriteEntry], Set<Path>)
  {
    let reader = try CopyArchive.reader(file)
    var entries: [Path: WriteEntry] = [:]
    for (entry, _) in reader.makeStreamingIterator() {
      guard let path = entry.path else { throw ComposeError("exported member has no name") }
      let components = try CopyArchive.components(path)
      guard entries.updateValue(entry, forKey: components) == nil else {
        throw ComposeError("duplicate entry in container export: \(path)")
      }
    }
    try reader.throwIfStreamFailed()
    if mounted && entries[[]] == nil {
      let entry = WriteEntry()
      entry.path = "."
      entry.fileType = .directory
      entry.permissions = 0o700
      entry.owner = 0
      entry.group = 0
      entries[[]] = entry
    }
    for (path, entry) in entries {
      guard
        path.isEmpty
          ? entry.fileType == .directory
          : path.count == 1 || entries[Array(path.dropLast())]?.fileType == .directory
      else {
        throw ComposeError(
          "invalid member hierarchy in container export: \(path.joined(separator: "/"))")
      }
    }

    var blocked = Set<Path>()
    for mount in mounts {
      let components = Self.split(mount.target)
      let resolved = try Self.resolve(
        components, entries: entries, blocked: [], followLink: true, allowMissing: true,
        label: label)
      blocked.insert(resolved)
      let declared = components.reduce(into: Path()) { path, component in
        switch component {
        case ".": break
        case "..": if !path.isEmpty { path.removeLast() }
        default: path.append(component)
        }
      }
      blocked.insert(declared)
    }
    return (entries, blocked)
  }

  private static let identityFileMounts = ["/etc/hosts", "/etc/hostname", "/etc/resolv.conf"].map {
    Mount(target: $0)
  }

  static func uploadMount(
    in snapshot: URL, destination: CopyLocation, mounts: [Mount], label: String
  ) throws -> (Mount, Path) {
    let mounts = mounts + identityFileMounts
    let requested = split(destination.path).filter { $0 != "." }
    let invalid = ComposeError("cannot verify the mount destination: \(label)")
    guard !requested.contains(".."), !requested.contains(where: { $0.utf8.contains(0) }),
      let selected = mounts.indices.first(where: {
        let mount = mounts[$0]
        return !mount.raw.isNull && requested.starts(with: split(mount.target))
      })
    else { throw invalid }
    let mount = mounts[selected]
    let target = split(mount.target)
    guard !target.isEmpty, mount.target == "/" + target.joined(separator: "/"),
      !target.contains("."), !target.contains("..")
    else { throw invalid }
    let (entries, _) = try index(snapshot, mounts: [], mounted: false, label: label)
    for depth in 1..<target.count {
      guard entries[Array(target.prefix(depth))]?.fileType == .directory else { throw invalid }
    }
    if let entry = entries[target], entry.fileType != .directory { throw invalid }
    for index in mounts.indices where index != selected {
      let declared = split(mounts[index].target)
      let resolved = try resolve(
        declared, entries: entries, blocked: [], followLink: true, allowMissing: true,
        label: label)
      guard
        ![declared, resolved].contains(where: {
          $0.starts(with: target) || target.starts(with: $0)
        })
      else {
        throw ComposeError("another mount or mask overlaps \(mount.target): \(label)")
      }
    }
    return (mount, Array(requested.dropFirst(target.count)))
  }

  static func uploadPath(
    in snapshot: URL, destination: CopyLocation, sourceName: String, mounts: [Mount],
    file: CopyArchive.RegularFile, label: String
  ) throws -> String {
    let (entries, blocked) = try index(
      snapshot, mounts: mounts + identityFileMounts, mounted: false, label: label)
    let requested = split(destination.path).filter { $0 != "." }
    let directory = requested.isEmpty || entries[requested]?.fileType == .directory
    guard !destination.assertsDirectory || directory else {
      throw ComposeError("copy destination must be a directory: \(label)")
    }
    let target = directory ? requested + [sourceName] : requested
    guard !target.contains(".."),
      !blocked.contains(where: { target.starts(with: $0) || $0.starts(with: target) })
    else { throw ComposeError("cannot verify the destination in the root filesystem: \(label)") }
    var parent = Path()
    for name in target.dropLast() {
      parent.append(name)
      guard entries[parent]?.fileType == .directory else {
        throw ComposeError("copy parent is missing, a link, or not a directory: \(label)")
      }
    }
    if let entry = entries[target] {
      guard entry.fileType == .regular, entry.hardlink == nil,
        try !entries.values.contains(where: {
          guard let link = $0.hardlink else { return false }
          return try CopyArchive.components(link) == target
        })
      else { throw ComposeError("refusing to overwrite a link or special file: \(label)") }
      guard entry.permissions & 0o7777 == file.permissions,
        entry.owner == file.owner, entry.group == file.group
      else { throw ComposeError("Apple's file transfer cannot change ownership or mode: \(label)") }
    } else {
      // vminitd uses the requested mode at open(2), with a 022 mask and a 0644 fallback for zero.
      guard file.permissions != 0, file.permissions & 0o022 == 0, file.owner == 0, file.group == 0,
        (entries[parent]?.permissions ?? 0) & 0o2000 == 0
      else {
        throw ComposeError(
          "Apple's file transfer needs a root-owned file with a nonzero mode preserved by umask 022: \(label)"
        )
      }
    }
    return "/" + target.joined(separator: "/")
  }

  func forEachEntry(_ body: (WriteEntry, ArchiveEntryReader?) throws -> Void) throws {
    let members = entries.keys.filter { $0.starts(with: root) }.sorted {
      $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count < $1.count
    }
    var sources: [Path: [Path]] = [:]
    for member in members {
      guard let entry = entries[member] else {
        throw ComposeError("incomplete container export")
      }
      if entry.fileType == .directory {
        try body(entry, nil)
      } else {
        let source = try backingPath(for: member)
        sources[source, default: []].append(member)
      }
    }

    let reader = try CopyArchive.reader(file)
    for (entry, payload) in reader.makeStreamingIterator() {
      guard let path = entry.path else { throw ComposeError("exported member has no name") }
      let key = try CopyArchive.components(path)
      guard let names = sources.removeValue(forKey: key), let first = names.first else { continue }
      entry.path = first.joined(separator: "/")
      try body(entry, payload)
      for name in names.dropFirst() {
        let link = WriteEntry()
        link.path = name.joined(separator: "/")
        link.hardlink = entry.path
        link.permissions = entry.permissions
        link.modificationDate = entry.modificationDate
        link.owner = entry.owner
        link.group = entry.group
        try body(link, nil)
      }
    }
    try reader.throwIfStreamFailed()
    guard sources.isEmpty else { throw ComposeError("incomplete container export") }
  }

  private func backingPath(for member: Path) throws -> Path {
    var current = member
    var seen = Set<Path>()
    while let hardlink = entries[current]?.hardlink {
      let target = try CopyArchive.components(hardlink)
      guard seen.insert(current).inserted,
        !blocked.contains(where: { target.starts(with: $0) }), entries[target] != nil
      else {
        throw ComposeError("unavailable hard link in container export: \(hardlink)")
      }
      current = target
    }
    if current != member && entries[current]?.fileType != .regular {
      throw ComposeError(
        "invalid hard link in container export: \(member.joined(separator: "/"))")
    }
    return current
  }

  private static func split(_ path: String) -> Path { path.split(separator: "/").map(String.init) }

  private static func resolve(
    _ path: Path, entries: [Path: WriteEntry], blocked: Set<Path>, followLink: Bool,
    allowMissing: Bool = false, label: String, mountRoot: Path? = nil
  ) throws -> Path {
    var resolved = Path()
    if blocked.contains(resolved) {
      throw MountCrossing(path: resolved, remaining: path, label: label)
    }
    var remaining = path[...]
    var linkCount = 0
    while let component = remaining.popFirst() {
      switch component {
      case ".": continue
      case "..":
        if !resolved.isEmpty {
          resolved.removeLast()
        } else if mountRoot != nil {
          throw ComposeError("cannot copy \(label): path leaves the stopped mount")
        }
        continue
      default: resolved.append(component)
      }
      if blocked.contains(resolved) {
        throw MountCrossing(path: resolved, remaining: Array(remaining), label: label)
      }
      guard let entry = entries[resolved] else {
        if allowMissing { continue }
        throw ComposeError("copy source does not exist in container export: \(label)")
      }
      if entry.fileType == .symbolicLink && (followLink || !remaining.isEmpty) {
        guard linkCount < 40, let target = entry.symlinkTarget, !target.isEmpty else {
          throw ComposeError("cannot resolve symbolic link in container export: \(label)")
        }
        linkCount += 1
        var targetPath = split(target)
        if target.hasPrefix("/") {
          if let mountRoot {
            guard targetPath.starts(with: mountRoot) else {
              throw ComposeError("cannot copy \(label): symbolic link leaves the stopped mount")
            }
            targetPath.removeFirst(mountRoot.count)
          }
          resolved.removeAll()
        } else {
          resolved.removeLast()
        }
        let expectedDirectory = target.hasSuffix("/") ? ["."] : []
        remaining = (targetPath + expectedDirectory + remaining)[...]
      } else if !remaining.isEmpty && entry.fileType != .directory {
        throw ComposeError("copy source parent is not a directory: \(label)")
      }
    }
    return resolved
  }

}

private func openCopySpool(_ file: URL) throws -> FileHandle {
  let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw copyPathError("cannot open", file.path) }
  return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

private func localCopyType(_ path: String, followLink: Bool = false) throws -> CopyFileType {
  var info = stat()
  let result = followLink ? stat(path, &info) : lstat(path, &info)
  guard result == 0 else {
    if errno == ENOENT { return .missing }
    throw copyPathError("cannot inspect", path)
  }
  switch info.st_mode & S_IFMT {
  case S_IFDIR: return .directory
  case S_IFREG: return .file
  case S_IFLNK: return .link
  default: return .other
  }
}

private func hostTar(_ arguments: [String], in directory: String? = nil, error: String) throws {
  if let directory {
    try extractHostTar(arguments, in: CopyLocation(directory).path, error: error)
    return
  }
  let child = Process()
  child.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
  child.arguments = arguments
  child.standardInput = FileHandle.nullDevice
  try runCopyProcess(child, error: error)
}

private func extractHostTar(_ arguments: [String], in directory: String, error: String) throws {
  let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
  guard fd >= 0 else { throw copyPathError("cannot open copy directory", directory) }
  defer { close(fd) }
  try extractHostTar(arguments, in: directory, fd: fd, error: error)
}

private func extractHostTar(_ arguments: [String], in directory: String, fd: Int32, error: String)
  throws
{
  func check(_ code: Int32) throws {
    guard code == 0 else { throw ComposeError("\(error): \(String(cString: strerror(code)))") }
  }
  var actions: posix_spawn_file_actions_t?
  try check(posix_spawn_file_actions_init(&actions))
  defer { posix_spawn_file_actions_destroy(&actions) }
  if #available(macOS 26, *) {
    try check(posix_spawn_file_actions_addfchdir(&actions, fd))
  } else {
    try check(posix_spawn_file_actions_addfchdir_np(&actions, fd))
  }
  try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
  let executable = "/usr/bin/tar"
  var argv = ([executable] + arguments).map { strdup($0) }
  defer { for item in argv { free(item) } }
  guard argv.allSatisfy({ $0 != nil }) else { throw ComposeError(error) }
  argv.append(nil)
  var pid: pid_t = 0
  try check(posix_spawn(&pid, executable, &actions, nil, &argv, environ))
  var status: Int32 = 0
  while waitpid(pid, &status, 0) == -1 {
    guard errno == EINTR else { throw copyPathError("cannot wait for tar in", directory) }
  }
  let signal = status & 0x7f
  let code = signal == 0 ? (status >> 8) & 0xff : 128 + signal
  guard code == 0 else { throw ComposeError(error, code: code) }
}

private func runCopyProcess(_ child: Process, error: String) throws {
  try child.run()
  child.waitUntilExit()
  let code = child.terminationStatus + (child.terminationReason == .uncaughtSignal ? 128 : 0)
  guard code == 0 else { throw ComposeError(error, code: code) }
}
