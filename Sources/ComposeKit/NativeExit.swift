import ContainerAPIClient
import ContainerResource
import ContainerRuntimeClient
import ContainerXPC
import Darwin
import Dispatch
import Foundation
import Synchronization
import XPC

extension XPCClient {
  fileprivate func request(_ message: XPCMessage, timeout: Double? = nil) async throws
    -> XPCMessage
  {
    let timer = timeout.map { seconds in
      let timer = DispatchSource.makeTimerSource()
      timer.setEventHandler { self.close() }
      timer.schedule(deadline: .now() + seconds)
      timer.activate()
      return timer
    }
    defer { timer?.cancel() }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await send(message)
    } onCancel: {
      self.close()
    }
  }
}

extension DispatchGroup {
  fileprivate func finish(within timeout: Double, check: () throws -> Void) rethrows -> Bool {
    let deadline = DispatchTime.now() + timeout
    while true {
      try check()
      if wait(timeout: min(deadline, .now() + .milliseconds(40))) == .success {
        try check()
        return true
      }
      if DispatchTime.now() >= deadline { return false }
    }
  }
}

struct NativeStart: Codable, Equatable, Sendable {
  struct Server: Codable, Equatable, Sendable {
    struct Birth: Codable, Equatable, Sendable {
      let seconds: UInt64
      let microseconds: UInt64
    }

    let pid: pid_t
    let birth: Birth?

    func predates(_ creation: Date) -> Bool {
      guard let birth else { return false }
      return Double(birth.seconds) + Double(birth.microseconds) / 1_000_000
        < creation.timeIntervalSince1970
    }

    static func read(_ pid: pid_t) -> Self {
      var info = proc_bsdinfo()
      let size = Int32(MemoryLayout<proc_bsdinfo>.size)
      let birth =
        proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_pid == UInt32(pid)
        ? Birth(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        : nil
      return Self(pid: pid, birth: birth)
    }
  }

  let root: URL
  let server: Server
  let created: Date
  let started: Date

  private static func selectedServer(root: URL, install: URL) -> Bool {
    let environment = ProcessInfo.processInfo.environment
    if let path = environment["CONTAINER_APP_ROOT"], !path.isEmpty {
      return URL(fileURLWithPath: path).standardizedFileURL.path == root.standardizedFileURL.path
    }
    let expected = install.appendingPathComponent("bin/container").resolvingSymlinksInPath()
    for directory in environment["PATH", default: ""].components(separatedBy: ":") {
      let path = URL(fileURLWithPath: directory).appendingPathComponent("container")
      guard FileManager.default.isExecutableFile(atPath: path.path) else { continue }
      return path.resolvingSymlinksInPath().path == expected.path
    }
    return false
  }

  struct Inventory: Sendable {
    var starts: [String: NativeStart] = [:]
    var created: Set<String> = []
  }

  static func read(
    _ records: [String: ContainerRecord], root: URL?, timeout: Double,
    status: RuntimeStatus? = nil, check: () throws -> Void
  ) rethrows -> Inventory? {
    try check()
    let finished = DispatchGroup()
    let result = Mutex<Inventory?>(nil)
    finished.enter()
    let query = Task.detached {
      defer { finished.leave() }
      let inventory = try? await fetch(records, root: root, status: status, timeout: timeout)
      result.withLock { $0 = inventory }
    }
    defer { query.cancel() }
    guard try finished.finish(within: timeout, check: check) else { return nil }
    return result.withLock { $0 }
  }

  fileprivate static func fetch(
    _ records: [String: ContainerRecord], root: URL?, status: RuntimeStatus?, timeout: Double
  ) async throws -> Inventory? {
    let api = XPCClient(service: NetworkClient.defaultServiceIdentifier)
    let health = try await api.request(XPCMessage(route: .ping), timeout: timeout)
    let pid = api.remotePid()
    guard pid > 0, health.string(key: .apiServerAppName) == "container-apiserver",
      let appPath = health.string(key: .appRoot),
      let appRoot = URL(string: appPath)?.standardizedFileURL,
      let installPath = health.string(key: .installRoot), let install = URL(string: installPath)
    else { return nil }
    if let root {
      guard appRoot.path == root.standardizedFileURL.path else { return nil }
    } else {
      guard selectedServer(root: appRoot, install: install) else { return nil }
    }
    let server = Server.read(pid)
    let request = XPCMessage(route: .containerList)
    let filters = ContainerListFilters(ids: Array(records.keys))
    request.set(key: .listFilters, value: try JSONEncoder().encode(filters))
    let response = try await api.request(request, timeout: timeout)
    guard api.remotePid() == pid, Server.read(pid) == server,
      let data = response.data(key: .containers)
    else { return nil }
    let snapshots = try JSONDecoder().decode([ContainerSnapshot].self, from: data)
    let formatter = ISO8601DateFormatter()
    var inventory = Inventory()
    for snapshot in snapshots {
      let config = snapshot.configuration
      guard status == nil || snapshot.status == status,
        let record = records[snapshot.id],
        config.labels == record.labels, config.image.digest == record.imageDigest,
        config.runtimeHandler == record.raw["configuration"]["runtimeHandler"].string,
        formatter.string(from: config.creationDate)
          == record.raw["configuration"]["creationDate"].string,
        snapshot.startedDate.map(formatter.string(from:))
          == record.raw["status"]["startedDate"].string
      else { continue }
      if let started = snapshot.startedDate {
        inventory.starts[snapshot.id] = Self(
          root: appRoot, server: server, created: config.creationDate, started: started)
      } else if snapshot.status == .stopped, server.predates(config.creationDate) {
        // Apple clears startedDate when it reloads the store.
        inventory.created.insert(snapshot.id)
      }
    }
    return inventory
  }
}

extension Engine {
  func observeIndependentExits(
    _ records: [ContainerRecord], check: () throws -> Void
  ) throws -> [String: NativeExit] {
    let attached = session.attached.withLock { Set($0.keys) }
    let candidates = try containerIndex(
      records.filter {
        $0.running && !attached.contains($0.id) && !project.isSupervisedOrRestarting($0.id)
          && !project.isObservingRun($0)
      })
    return try NativeExit.observe(candidates, session: session, check: check)
  }
}

final class NativeExit: Sendable {
  private final class Reply: Sendable {
    let finished = DispatchGroup()
    let code = Mutex<Int32?>(nil)
  }

  private let reply = Reply()
  private let task: Task<Void, Never>
  private let start: NativeStart
  private let id: String

  static func observe(
    _ records: [String: ContainerRecord], session: Session? = nil, check: () throws -> Void
  ) rethrows -> [String: NativeExit] {
    let candidates = records.filter {
      $0.value.running && $0.value.startIdentity != nil
        && $0.value.raw["configuration"]["runtimeHandler"] == "container-runtime-linux"
    }
    guard !candidates.isEmpty,
      let starts = try NativeStart.read(
        candidates, root: nil, timeout: 1, status: .running, check: check)?.starts
    else { return [:] }
    func enroll(_ cache: inout [String: NativeExit]) -> [String: NativeExit] {
      var observers: [String: NativeExit] = [:]
      for (id, start) in starts {
        guard let record = candidates[id] else { continue }
        if cache[id]?.start != start || cache[id]?.failed == true {
          cache[id] = NativeExit(record: record, start: start)
        }
        observers[id] = cache[id]
      }
      return observers
    }
    if let session { return session.nativeExits.withLock { enroll(&$0) } }
    var cache: [String: NativeExit] = [:]
    return enroll(&cache)
  }

  private init(record: ContainerRecord, start: NativeStart) {
    self.start = start
    id = record.id
    reply.finished.enter()
    task = Task.detached { [reply] in
      defer { reply.finished.leave() }
      let code = try? await Self.wait(record, start: start)
      reply.code.withLock { $0 = code }
    }
  }

  deinit { task.cancel() }

  var failed: Bool {
    reply.finished.wait(timeout: .now()) == .success && reply.code.withLock { $0 == nil }
  }

  func stillRunning(_ record: ContainerRecord, check: () throws -> Void) rethrows -> Bool {
    guard reply.finished.wait(timeout: .now()) == .success else { return true }
    guard
      let current = try NativeStart.read(
        [record.id: record], root: start.root, timeout: 1, check: check)
    else { return true }
    return current.starts[id] == start
  }

  func exitCode(check: () throws -> Void) rethrows -> Int32? {
    guard try reply.finished.finish(within: 1, check: check) else { return nil }
    return reply.code.withLock { $0 }
  }

  func verifiedExitCode(
    for record: ContainerRecord, check: () throws -> Void
  ) rethrows -> Int32? {
    guard let code = try exitCode(check: check), try matchesStopped(record, check: check)
    else { return nil }
    return code
  }

  func matchesStopped(_ record: ContainerRecord, check: () throws -> Void) rethrows -> Bool {
    guard record.id == id, record.operationFinished,
      let current = try NativeStart.read(
        [id: record], root: start.root, timeout: 1, status: .stopped, check: check)
    else { return false }
    return current.starts[id] == start
  }

  func saveExit(
    _ code: Int32, for record: ContainerRecord, in project: Project, check: () throws -> Void
  ) rethrows {
    guard start.server.birth != nil else { return }
    try project.recordNativeExit(NativeExitStatus(start: start, code: code), for: record) {
      try matchesStopped(record, check: check)
    }
  }

  private static func wait(_ record: ContainerRecord, start: NativeStart) async throws -> Int32? {
    let id = record.id
    let label = RuntimeClient.machServiceLabel(runtime: "container-runtime-linux", id: id)
    let discovery = XPCClient(service: label)
    let request = XPCMessage(route: RuntimeRoutes.createEndpoint.rawValue)
    let response = try await discovery.request(request, timeout: 1)
    guard let endpoint = response.endpoint(key: RuntimeKeys.runtimeServiceEndpoint.rawValue) else {
      return nil
    }
    // The anonymous endpoint stays with this runtime even if launchd reuses the service name.
    let client = XPCClient(connection: xpc_connection_create_from_endpoint(endpoint), label: label)
    guard
      let current = try await NativeStart.fetch(
        [id: record], root: start.root, status: .running, timeout: 1),
      current.starts[id] == start
    else { return nil }
    let wait = XPCMessage(route: RuntimeRoutes.wait.rawValue)
    wait.set(key: RuntimeKeys.id.rawValue, value: id)
    let result = try await client.request(wait)
    guard let value = xpc_dictionary_get_value(result.underlying, RuntimeKeys.exitCode.rawValue),
      xpc_get_type(value) == XPC_TYPE_INT64
    else { return nil }
    let code = xpc_int64_get_value(value)
    guard (0...255).contains(code),
      result.date(key: RuntimeKeys.exitedAt.rawValue).timeIntervalSince1970 > 0
    else { return nil }
    return Int32(code)
  }
}
