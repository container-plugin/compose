import Darwin
import Foundation
import Synchronization

enum WatchExitUpdate: Sendable {
  case beginStop(ContainerRecord)
  case endStop(ContainerRecord, signaled: Bool)
  case retire(ContainerRecord)
  case enroll(ContainerRecord)
}

final class Session: Sendable {
  enum Operation {
    case command, scheduledJob, detachedCleanup
  }

  struct LockBusy: Error {}

  private let locks = Mutex<[Int32]>([])
  let startedAt = Date()
  let jobs = Mutex<[String: Int32]>([:])
  let nativeExits = Mutex<[String: NativeExit]>([:])
  let attached = Mutex<[String: AttachedStart]>([:])
  let liveLogServices = Mutex<Set<String>>([])
  let liveLogs = Mutex<[String: LiveLog]>([:])
  let foregroundStartup = Mutex<(@Sendable (Bool, [ContainerRecord]?) throws -> Void)?>(nil)
  let foregroundRetirements = Mutex<Set<String>>([])
  let watchExitUpdate = Mutex<(@Sendable (WatchExitUpdate) throws -> Void)?>(nil)

  func checkForegroundStartup(
    observingExits: Bool = false, inventory: [ContainerRecord]? = nil
  ) throws {
    let check = foregroundStartup.withLock { $0 }
    try check?(observingExits, inventory)
  }

  func acquire(
    _ project: String, dryRun: Bool, operation: Operation = .command,
    cancellation: WatchCancellation? = nil
  ) throws {
    guard !dryRun else { return }
    try cancellation?.check()
    let directory = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/Application Support/container-compose/locks", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    func acquireFile(_ suffix: String, mode: Int32) throws -> Int32 {
      let path = directory.appendingPathComponent(digest(project) + suffix).path
      let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0 else {
        throw ComposeError("cannot open project lock: \(String(cString: strerror(errno)))")
      }
      let waitsForWatch = cancellation != nil && mode & LOCK_NB == 0
      let poll = DispatchSemaphore(value: 0)
      var acquired = false
      defer { if !acquired { close(fd) } }
      while flock(fd, waitsForWatch ? mode | LOCK_NB : mode) != 0 {
        let error = errno
        try cancellation?.check()
        if error == EINTR { continue }
        if waitsForWatch && error == EWOULDBLOCK {
          _ = poll.wait(timeout: .now() + .milliseconds(40))
          continue
        }
        if error == EWOULDBLOCK {
          if operation == .detachedCleanup { throw LockBusy() }
          throw ComposeError("another Compose operation is modifying project \(project)")
        }
        throw ComposeError("cannot lock project: \(String(cString: strerror(error)))")
      }
      acquired = true
      return fd
    }
    var held: [Int32] = []
    do {
      if operation == .command { held.append(try acquireFile(".command", mode: LOCK_EX | LOCK_NB)) }
      let mode = operation == .detachedCleanup ? LOCK_EX | LOCK_NB : LOCK_EX
      held.append(try acquireFile(".lock", mode: mode))
      try cancellation?.check()
      locks.withLock { $0 = held }
    } catch {
      for fd in held { close(fd) }
      throw error
    }
  }

  func release() {
    locks.withLock { held in
      for descriptor in held.reversed() { close(descriptor) }
      held.removeAll()
    }
  }
}
