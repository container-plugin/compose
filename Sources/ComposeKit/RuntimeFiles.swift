import Darwin
import Foundation

struct RuntimeFile {
  let location: URL
  let contents: Data
  let mode: UInt16

  func install(modificationTime: time_t? = nil) throws {
    try publish(modificationTime: modificationTime, locked: false).close()
  }

  func installLocked() throws -> FileHandle {
    try publish(modificationTime: nil, locked: true)
  }

  private func publish(modificationTime: time_t?, locked: Bool) throws -> FileHandle {
    let manager = FileManager.default
    let directory = location.deletingLastPathComponent()
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let temporary = directory.appendingPathComponent(UUID().uuidString)
    let flags = O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC
    let fd = open(temporary.path, locked ? flags | O_EXLOCK : flags, 0o600)
    guard fd >= 0 else {
      throw ComposeError("cannot stage a Compose file: \(String(cString: strerror(errno)))")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? manager.removeItem(at: temporary) }
    try handle.write(contentsOf: contents)
    if let modificationTime {
      try Self.setModificationTime(modificationTime, for: fd)
    }
    guard fchmod(fd, mode) == 0, rename(temporary.path, location.path) == 0 else {
      throw ComposeError("cannot install a Compose file: \(String(cString: strerror(errno)))")
    }
    return handle
  }

  static func setModificationTime(_ seconds: time_t, for fd: Int32) throws {
    let time = timeval(tv_sec: seconds, tv_usec: 0)
    guard [time, time].withUnsafeBufferPointer({ futimes(fd, $0.baseAddress) }) == 0 else {
      throw ComposeError("cannot set Compose file timestamp: \(String(cString: strerror(errno)))")
    }
  }
}

extension Project {
  func runtimeFiles(_ id: String) -> URL {
    Self.runtimeFiles(project: name, id: id)
  }

  static var runtimeDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/container-compose", isDirectory: true)
  }

  static func runtimeFiles(project: String, id: String) -> URL {
    runtimeDirectory
      .appendingPathComponent("files", isDirectory: true)
      .appendingPathComponent(digest(project), isDirectory: true)
      .appendingPathComponent(digest(id), isDirectory: true)
  }
}

extension Engine {
  func installRuntimeFiles(
    _ launch: ContainerLaunch, id: String, stagedImages: StagedImageMounts? = nil
  ) throws {
    guard !cli.dryRun else { return }
    guard !project.hasAttachedRun(id) else {
      throw ComposeError("container name \(id) is already in use")
    }
    if FileManager.default.fileExists(atPath: project.detachedRunFile(id).path)
      || FileManager.default.fileExists(atPath: project.attachedRunFile(id).path)
    {
      discardRuntimeFiles(id)
    }
    let staging = try stagedImages ?? stageImageMounts(launch.imageMounts, id: id)
    defer { if stagedImages == nil { staging?.discard() } }
    do {
      try launch.volumeInitialization?.prepare(in: self)
      for file in launch.files { try file.install() }
      try staging?.install()
      for mirror in launch.bindFileMirrors { try mirror.install() }
      for mount in launch.volumeExports {
        try mount.bindReceipt(in: project.runtimeFiles(id))?.install()
      }
      try launch.modelRelay?.install(in: self, start: launch.oneOff)
      if let settings = launch.hosts { try prepareHosts(id, settings: settings) }
    } catch {
      discardRuntimeFiles(id)
      throw error
    }
  }

  func stageImageMounts(_ mounts: [ImageMount], id: String, images: [ImageTarget: String]? = nil)
    throws -> StagedImageMounts?
  {
    guard !cli.dryRun, !mounts.isEmpty else { return nil }
    let directory = project.runtimeFiles(id).deletingLastPathComponent()
      .appendingPathComponent(UUID().uuidString)
    return try StagedImageMounts(mounts, directory: directory, in: self, images: images)
  }

  func discardRuntimeFiles(_ id: String) {
    guard !cli.dryRun else { return }
    do {
      try ModelRelay.load(project: project.name, consumer: id)?.release(
        in: self, deleteNetwork: true)
    } catch {
      warn("cannot remove the model relay for \(id): \(error.localizedDescription)")
      return
    }
    discardHosts(id)
    let directory = project.runtimeFiles(id)
    if FileManager.default.fileExists(atPath: directory.path) {
      do { try FileManager.default.removeItem(at: directory) } catch {
        warn("cannot remove generated files for \(id): \(error.localizedDescription)")
      }
    }
    _ = rmdir(directory.deletingLastPathComponent().path)
  }
}
