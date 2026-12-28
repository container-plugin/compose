import Darwin
import Foundation

struct ServiceSettings: Codable {
  let hash: String
  let policy: RestartPolicy?
  let healthcheck: Healthcheck?
  let healthcheckConfig: Value?
  let entrypoint: [String]?
  let input: Bool?
  let terminal: Bool?
  let logging: LogPolicy?

  init(_ config: Value, project: Project, service: String) throws {
    policy = try RestartPolicy(config, service: service)
    healthcheck = nil
    healthcheckConfig = .object(config["healthcheck"].object)
    entrypoint = config["entrypoint"].isNull ? nil : config["entrypoint"].strings
    input = config["stdin_open"].bool
    terminal = config["tty"].bool
    logging = try LogPolicy(config, project: project, service: service)
    try Healthcheck(config["healthcheck"])?.validate()
    hash = try project.serviceHash(service)
  }

  func file(in project: Project, id: String) throws -> RuntimeFile {
    try RuntimeFile(
      location: project.serviceSettingsFile(id), contents: JSONEncoder().encode(self), mode: 0o600)
  }
}

final class ReplicaRestart {
  private let marker: URL
  private let descriptor: Int32

  init(_ marker: URL, id: String) throws {
    let fd = open(
      marker.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
    guard fd >= 0 else { throw ComposeError("cannot mark restart of \(id)") }
    self.marker = marker
    descriptor = fd
  }

  deinit {
    _ = unlink(marker.path)
    close(descriptor)
    _ = rmdir(marker.deletingLastPathComponent().path)
  }
}

extension Project {
  func serviceSettings(for record: ContainerRecord) -> ServiceSettings? {
    guard record.project == name, !record.oneOff,
      let contents = try? Data(contentsOf: serviceSettingsFile(record.id)),
      let settings = try? JSONDecoder().decode(ServiceSettings.self, from: contents),
      settings.hash == record.configHash
    else { return nil }
    return settings
  }

  func serviceSettingsFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("service.json")
  }

  func supervisorFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("supervisor")
  }

  func claimSupervisor(_ id: String, request: UUID) throws -> FileHandle? {
    let fd = open(supervisorFile(id).path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ComposeError("cannot open supervision request for \(id)") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      if errno == EWOULDBLOCK { return nil }
      throw ComposeError("cannot lock supervision request for \(id)")
    }
    let token = Data(request.uuidString.utf8)
    try handle.write(contentsOf: token)
    try handle.truncate(atOffset: UInt64(token.count))
    return handle
  }

  func verifySupervisorOwnership(_ id: String) throws {
    var file = stat()
    var inherited = stat()
    guard lstat(supervisorFile(id).path, &file) == 0, fstat(STDIN_FILENO, &inherited) == 0,
      file.st_dev == inherited.st_dev, file.st_ino == inherited.st_ino,
      fcntl(STDIN_FILENO, F_SETFD, FD_CLOEXEC) == 0,
      flock(STDIN_FILENO, LOCK_EX | LOCK_NB) == 0
    else { throw ComposeError("invalid supervision ownership for \(id)") }
  }

  func supervisorToken(_ id: String) -> UUID? {
    guard let data = try? Data(contentsOf: supervisorFile(id)) else { return nil }
    return UUID(uuidString: String(decoding: data.prefix { $0 != 0 }, as: UTF8.self))
  }

  func needsSupervisor(_ id: String) -> Bool {
    FileManager.default.fileExists(atPath: serviceSettingsFile(id).path)
  }

  func isSupervised(_ id: String) -> Bool {
    let fd = open(supervisorFile(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
  }

  private func restartMarker(_ id: String) -> URL {
    runtimeFiles(id).appendingPathExtension("restart")
  }

  func holdRestart(_ id: String) throws -> ReplicaRestart? {
    guard needsSupervisor(id) else { return nil }
    return try ReplicaRestart(restartMarker(id), id: id)
  }

  func isRestarting(_ id: String) -> Bool {
    let fd = open(restartMarker(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
    guard fd >= 0 else { return errno == EWOULDBLOCK }
    close(fd)
    return false
  }

  func isSupervisedOrRestarting(_ id: String) -> Bool {
    isRestarting(id) || isSupervised(id)
  }

  // A stop must either prevent the next start or stop the guest that just started.
  func withServiceLock<T>(_ id: String, _ action: () throws -> T) throws -> T {
    let fd = open(serviceSettingsFile(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ComposeError("cannot open service settings for \(id)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else {
      throw ComposeError("cannot lock service settings for \(id)")
    }
    return try action()
  }

  func stopping(_ id: String, dryRun: Bool, _ stop: () throws -> Void) throws {
    guard !dryRun, needsSupervisor(id) else { return try stop() }
    try withServiceLock(id) {
      try stop()
      guard isSupervised(id) else { return }
      let file = supervisorFile(id)
      guard try Data(contentsOf: file).last != 0 else { return }
      let handle = try FileHandle(forWritingTo: file)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: Data([0]))
    }
    let deadline = DispatchTime.now() + .seconds(6)
    let poll = DispatchSemaphore(value: 0)
    while isSupervised(id) {
      guard DispatchTime.now() < deadline else {
        throw ComposeError("timed out waiting for supervision of \(id) to end")
      }
      _ = poll.wait(timeout: .now() + .milliseconds(40))
    }
  }
}
