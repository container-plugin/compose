import Darwin
import Foundation

final class AttachedStart: Sendable {
  enum Owner: Sendable {
    case supervisor
    case client(AttachedProcessIdentity?)
  }

  let process: Process
  let instance: ContainerRecord?
  private let owner: Owner

  init(process: Process, instance: ContainerRecord?, owner: Owner) {
    self.process = process
    self.instance = instance
    self.owner = owner
  }

  var supervised: Bool {
    if case .supervisor = owner { return true }
    return false
  }

  deinit {
    if case .client(let identity) = owner { identity?.stop() }
  }
}

struct ExitStatus: Codable {
  let time: Date?
  let instance: String
  let code: Int32
}

struct NativeExitStatus: Codable {
  let start: NativeStart
  let code: Int32

  func code(matching current: NativeStart?) -> Int32? {
    guard start.server.birth != nil, start == current, (0...255).contains(code) else { return nil }
    return code
  }
}

extension ContainerRecord {
  var startIdentity: String? {
    guard let project, let service, let configHash, let imageDigest,
      let created = raw["configuration"]["creationDate"].string,
      let started = raw["status"]["startedDate"].string
    else { return nil }
    return digest(
      ([project, service, id, configHash, imageDigest, created, started]
        + (labels[Label.runID].map { [$0] } ?? [])).joined(separator: "\0"))
  }
}

extension Project {
  private func exitFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("exit-status.json")
  }

  private func nativeExitFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("native-exit-status.json")
  }

  func nativeExitStatus(for record: ContainerRecord) -> NativeExitStatus? {
    guard record.project == name, record.state == "stopped", record.operationExitCode == nil,
      record.startIdentity != nil,
      let data = try? Data(contentsOf: nativeExitFile(record.id))
    else { return nil }
    return try? JSONDecoder().decode(NativeExitStatus.self, from: data)
  }

  func recordNativeExit(
    _ exit: NativeExitStatus, for record: ContainerRecord, verifying: () throws -> Bool
  ) rethrows {
    guard record.project == name, record.state == "stopped" else { return }
    let location = nativeExitFile(record.id)
    let directory = location.deletingLastPathComponent()
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      warn("could not save exit status for \(record.id): \(error.localizedDescription)")
      return
    }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return }
    defer { close(fd) }
    // Verify under the writer lock so a waiter for an older start cannot overwrite a newer exit.
    guard flock(fd, LOCK_EX) == 0, try verifying() else { return }
    do {
      let contents = try JSONEncoder().encode(exit)
      try RuntimeFile(location: location, contents: contents, mode: 0o600).install()
    } catch {
      warn("could not save exit status for \(record.id): \(error.localizedDescription)")
    }
  }

  func clearExitStatus(_ id: String) throws {
    let file = exitFile(id)
    do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile { return }
  }

  func exitCode(for record: ContainerRecord) -> Int? {
    if let native = record.operationExitCode { return native }
    guard record.operationFinished else { return nil }
    return savedExit(for: record).map { Int($0.code) }
  }

  func savedExit(for record: ContainerRecord) -> ExitStatus? {
    guard let saved = latestExit(for: record), saved.instance == exitIdentity(for: record) else {
      return nil
    }
    return saved
  }

  func exitIdentity(for record: ContainerRecord) -> String? {
    if let identity = record.startIdentity { return identity }
    guard record.scheduled, record.operationFinished else { return nil }
    return ObservedStart.read(record, in: self)?.instance
  }

  fileprivate func latestExit(for record: ContainerRecord) -> ExitStatus? {
    guard record.project == name, let data = try? Data(contentsOf: exitFile(record.id)),
      let saved = try? JSONDecoder().decode(ExitStatus.self, from: data),
      (0...255).contains(saved.code)
    else { return nil }
    return saved
  }

  func recordExit(_ code: Int32, for record: ContainerRecord) {
    guard record.project == name, record.operationFinished,
      let instance = exitIdentity(for: record),
      (0...255).contains(code)
    else { return }
    do {
      let contents = try JSONEncoder().encode(
        ExitStatus(time: Date(), instance: instance, code: code))
      try RuntimeFile(location: exitFile(record.id), contents: contents, mode: 0o600).install()
    } catch {
      warn("could not save exit status for \(record.id): \(error.localizedDescription)")
    }
  }
}

extension Engine {
  func nativeStoppedStatus(for records: [String: ContainerRecord], checkCreation: Bool) throws
    -> (codes: [String: Int32], created: Set<String>)
  {
    guard !cli.dryRun else { return ([:], []) }
    let saved = records.compactMapValues { project.nativeExitStatus(for: $0) }
    let candidates = records.filter {
      saved[$0.key] != nil || (checkCreation && $0.value.needsCreationCheck)
    }
    guard !candidates.isEmpty,
      let inventory = try NativeStart.read(
        candidates, root: nil, timeout: 1, status: .stopped, check: cli.checkInterruption)
    else { return ([:], []) }
    var codes: [String: Int32] = [:]
    for (id, exit) in saved { codes[id] = exit.code(matching: inventory.starts[id]) }
    return (codes, inventory.created)
  }

  func statusSnapshot(_ services: [String], includeOneOff: Bool) throws -> (
    records: [ContainerRecord], restarting: Set<String>
  ) {
    let observed = try operationRecords(services, includeOneOff: includeOneOff)
    return try statusSnapshot(observed) { try records(services, includeOneOff: includeOneOff) }
  }

  func statusSnapshot(
    _ observed: [ContainerRecord], refresh: () throws -> [ContainerRecord]
  ) throws -> (records: [ContainerRecord], restarting: Set<String>) {
    func restarting(_ records: [ContainerRecord]) -> Set<String> {
      Set(
        records.filter { $0.operationFinished && project.isSupervisedOrRestarting($0.id) }.map(\.id)
      )
    }
    let pending = restarting(observed)
    // An entire retry can finish between Apple's inventory read and the supervisor lock check.
    for record in observed where record.operationFinished && !pending.contains(record.id) {
      if let saved = project.latestExit(for: record),
        saved.instance != project.exitIdentity(for: record)
      {
        let current = try refresh()
        return (current, restarting(current))
      }
    }
    return (observed, pending)
  }

  func waitForFinishedStart(
    _ id: String, matching launch: (ContainerRecord) -> Bool, while enabled: () -> Bool = { true }
  ) -> ContainerRecord? {
    let deadline = DispatchTime.now() + .seconds(5)
    let poll = DispatchSemaphore(value: 0)
    var identity: String?
    while enabled() {
      guard let current = try? cli.inventory().first(where: { $0.id == id }),
        current.project == project.name, launch(current), let started = current.startIdentity,
        identity == nil || started == identity
      else { return nil }
      if current.operationFinished { return current }
      identity = started
      if DispatchTime.now() >= deadline { return nil }
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(100)))
    }
    return nil
  }

  func waitForFinishedStart(
    _ launched: ContainerRecord, while enabled: () -> Bool = { true }
  ) -> ContainerRecord? {
    guard let identity = launched.startIdentity else { return nil }
    return waitForFinishedStart(
      launched.id,
      matching: { $0.startIdentity == identity && $0.isSameContainer(as: launched) },
      while: enabled)
  }

  func attachedExit(_ start: AttachedStart) -> Int32 {
    var observed: ContainerRecord?
    if !start.supervised, start.process.terminationReason == .exit, let launched = start.instance,
      let current = waitForFinishedStart(launched)
    {
      observed = current
    }
    return attachedExit(start, observed: observed)
  }

  func attachedExit(_ start: AttachedStart, observed: ContainerRecord?) -> Int32 {
    let code = cli.terminationCode(start.process)
    if !start.supervised, start.process.terminationReason == .exit, let launched = start.instance,
      let identity = launched.startIdentity, let observed, observed.operationFinished,
      observed.isSameContainer(as: launched), observed.startIdentity == identity,
      project.savedExit(for: observed)?.code != code
    {
      project.recordExit(code, for: observed)
    }
    return code
  }
}
