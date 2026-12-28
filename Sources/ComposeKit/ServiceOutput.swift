import Darwin
import Foundation
import Synchronization

struct LogPolicy: Codable, Sendable {
  let disabled: Bool
  let size: Int?
  let count: Int
  let compress: Bool?
  let bufferSize: Int?
  let metadata: LogMetadata?

  init(_ config: Value, project: Project, service: String) throws {
    let logging = config["logging"]
    let driver = logging["driver"].string ?? config["log_driver"].string ?? "json-file"
    guard ["json-file", "local", "none"].contains(driver) else {
      throw ComposeError("service \(service) needs an external logging driver: \(driver)")
    }
    disabled = driver == "none"
    let options = logging["options"].isNull ? config["log_opt"] : logging["options"]
    for key in options.object.keys
    where disabled
      || (!LogMetadata.options.contains(key)
        && !["max-size", "max-file", "compress", "mode", "max-buffer-size"].contains(key))
    {
      throw ComposeError("unsupported \(driver) logging option \(key) for service \(service)")
    }
    let field = Normalization(
      path: "services.\(service).logging.options", directory: project.directory,
      options: Options(command: "create"), environment: [:])
    metadata = try LogMetadata(options.object, field: field)
    let mode = try options.object["mode"].map(field.at("mode").scalar)
    switch mode {
    case "non-blocking":
      let option = field.at("max-buffer-size")
      let limit = try options.object["max-buffer-size"].map(option.bytes) ?? (1024 * 1024)
      guard limit >= 0 else { throw option.error("must be a nonnegative byte size") }
      bufferSize = limit
    case nil, "", "blocking":
      guard options.object["max-buffer-size"] == nil else {
        throw field.at("max-buffer-size").error("requires mode=non-blocking")
      }
      bufferSize = nil
    default:
      throw field.at("mode").error("must be blocking or non-blocking")
    }
    if let value = options.object["max-size"] {
      let limit = try field.at("max-size").bytes(value)
      let minimum = driver == "local" ? 0 : 1
      guard limit >= minimum else {
        throw field.at("max-size").error("must be at least \(minimum)")
      }
      size = limit
    } else {
      size = driver == "local" ? 20 * 1024 * 1024 : nil
    }
    count =
      try options.object["max-file"].map {
        let minimum = driver == "local" ? 0 : 1
        return max(1, try field.at("max-file").integer($0, range: minimum...Int.max))
      } ?? (driver == "local" ? 5 : 1)
    if let value = options.object["compress"] {
      let option = field.at("compress")
      switch try option.scalar(value) {
      case "1", "t", "T", "true", "True", "TRUE": compress = true
      case "0", "f", "F", "false", "False", "FALSE": compress = false
      default: throw option.error("must be a boolean")
      }
    } else {
      compress = driver == "local"
    }
    if driver == "json-file", compress == true, size == nil || count < 2 {
      throw field.at("compress").error("requires a positive max-size and max-file of at least 2")
    }
    if driver == "local", compress == true, count == 1 {
      throw field.at("compress").error("requires a max-file of at least 2")
    }
  }
}

struct LogChunk: Codable, Sendable {
  let time: Date
  let error: Bool
  let bytes: Data
  var start: UUID? = nil
  var finished: Bool? = nil
  var exitCode: Int32? = nil
  var attrs: [String: String]? = nil
}

struct ObservedStart: Codable, Equatable {
  let instance: String
  let input: UUID?
  let terminal: Bool
  let disabled: Bool
  let supervisor: UUID?
  let output: UUID?
  var runID: String? = nil

  static func read(_ record: ContainerRecord, in project: Project) -> Self? {
    read(record, projectName: project.name)
  }

  static func read(_ record: ContainerRecord, projectName: String) -> Self? {
    let url = Project.runtimeFiles(project: projectName, id: record.id)
      .appendingPathComponent("observed.json")
    guard let data = try? RuntimeFileSnapshot.readPrivate(url),
      let start = try? JSONDecoder().decode(Self.self, from: data)
    else { return nil }
    if let identity = record.startIdentity { return start.instance == identity ? start : nil }
    // Apple can forget the start date of a retained, stopped job.
    guard record.scheduled, record.operationFinished, let runID = record.labels[Label.runID],
      start.runID == runID
    else { return nil }
    return start
  }
}

extension Project {
  func logFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("output.jsonl")
  }

  private func runLogDirectory(_ id: String, runID: UUID) -> URL {
    runtimeFiles(id).appendingPathComponent(runID.uuidString, isDirectory: true)
  }

  func logFile(for record: ContainerRecord) -> URL {
    guard record.oneOff, let runID = record.labels[Label.runID].flatMap(UUID.init(uuidString:))
    else { return logFile(record.id) }
    return runLogDirectory(record.id, runID: runID).appendingPathComponent("output.jsonl")
  }

  func installRunLogging(_ logging: LogPolicy, id: String, runID: String) throws {
    guard let runID = UUID(uuidString: runID) else {
      throw ComposeError("invalid logging run identity for \(id)")
    }
    try RuntimeFile(
      location: runLogDirectory(id, runID: runID).appendingPathComponent("logging.json"),
      contents: JSONEncoder().encode(logging), mode: 0o600
    ).install()
  }

  private func runLoggingFile(_ record: ContainerRecord) -> URL? {
    guard record.project == name, record.oneOff,
      let runID = record.labels[Label.runID].flatMap(UUID.init(uuidString:))
    else { return nil }
    return runLogDirectory(record.id, runID: runID).appendingPathComponent("logging.json")
  }

  func runLogging(_ record: ContainerRecord) throws -> LogPolicy? {
    guard let file = runLoggingFile(record) else { return nil }
    do {
      return try JSONDecoder().decode(LogPolicy.self, from: Data(contentsOf: file))
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    }
  }

  func runOutputLock(_ record: ContainerRecord, publishing: Bool) throws -> FileHandle? {
    guard let file = runLoggingFile(record) else { return nil }
    let mode = publishing ? O_EXLOCK | O_NONBLOCK : O_SHLOCK
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | mode)
    if fd < 0, errno == ENOENT { return nil }
    guard fd >= 0 else { throw ComposeError("cannot lock output for \(record.id)") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  func isLogSupervised(_ record: ContainerRecord) -> Bool {
    record.oneOff ? isObservingRun(record) : isSupervised(record.id)
  }

  func serviceLoggingDisabled(_ id: String) throws -> Bool {
    guard needsSupervisor(id) else { return false }
    let data = try Data(contentsOf: serviceSettingsFile(id))
    return try JSONDecoder().decode(ServiceSettings.self, from: data).logging?.disabled == true
  }

  func inputFile(_ id: String, _ token: UUID) -> URL {
    runtimeFiles(id).appendingPathComponent("input-\(token.uuidString)")
  }
}

final class LiveLog: Sendable {
  private static let prefix = "attachment-"
  private let url: URL
  let handle: FileHandle
  let blockSize: UInt64?

  init(directory: URL, start: UUID? = nil) throws {
    let scope = start.map { $0.uuidString + "." } ?? ""
    url = directory.appendingPathComponent(Self.prefix + scope + UUID().uuidString)
    let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_EXLOCK, 0o600)
    guard descriptor >= 0 else { throw ComposeError("cannot open live service output") }
    handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var filesystem = statfs()
    blockSize =
      fstatfs(descriptor, &filesystem) == 0 && filesystem.f_bsize > 0
      ? UInt64(filesystem.f_bsize) : nil
  }

  deinit { _ = unlink(url.path) }

  static func deliver(in directory: URL, start: UUID, chunks: () -> [LogChunk]) throws {
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let scope = prefix + start.uuidString + "."
    var encoded: Data?
    for name in names where name.hasPrefix(prefix) {
      let url = directory.appendingPathComponent(name)
      let fd = open(url.path, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { continue }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      if flock(fd, LOCK_SH | LOCK_NB) == 0 {
        _ = unlink(url.path)
        continue
      }
      guard errno == EWOULDBLOCK, !name.contains(".") || name.hasPrefix(scope) else { continue }
      if encoded == nil {
        let encoder = JSONEncoder()
        encoded = try chunks().reduce(into: Data()) { data, chunk in
          data.append(try encoder.encode(chunk))
          data.append(10)
        }
      }
      if let encoded { try file.write(contentsOf: encoded) }
    }
  }
}

struct LogRotation {
  private let handle: FileHandle

  init?(url: URL, create: Bool) throws {
    let path = url.appendingPathExtension("lock").path
    let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT : 0)
    let fd = open(path, flags, 0o600)
    if fd < 0 && !create && errno == ENOENT { return nil }
    guard fd >= 0 else { throw ComposeError("cannot open managed service output lock") }
    handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  func withLock<T>(_ mode: Int32, _ action: () throws -> T) throws -> T {
    while flock(handle.fileDescriptor, mode) != 0 {
      if errno != EINTR { throw ComposeError("cannot lock managed service output") }
    }
    defer { flock(handle.fileDescriptor, LOCK_UN) }
    return try action()
  }
}

private struct LogWriter {
  let url: URL
  let policy: LogPolicy?
  let rotation: LogRotation?
  var handle: FileHandle
  var length: UInt64

  init(url: URL, policy: LogPolicy?) throws {
    self.url = url
    self.policy = policy
    rotation = try policy?.size == nil ? nil : LogRotation(url: url, create: true)
    handle = try Self.openFile(url)
    length = try handle.seekToEnd()
  }

  private static func openFile(_ url: URL, fresh: Bool = false) throws -> FileHandle {
    let flags = O_APPEND | O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | (fresh ? O_TRUNC : 0)
    let fd = open(url.path, flags, 0o600)
    guard fd >= 0 else { throw ComposeError("cannot open managed service output") }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  mutating func write(_ chunk: LogChunk) throws {
    let data = try JSONEncoder().encode(chunk) + Data([10])
    if chunk.finished != true, let policy, let limit = policy.size, length > 0, length >= limit,
      let rotation
    {
      let archive = url.appendingPathExtension("1")
      handle = try rotation.withLock(LOCK_EX) {
        let pending = url.appendingPathExtension("next")
        defer { _ = unlink(pending.path) }
        let next = try Self.openFile(pending, fresh: true)
        var previous = stat()
        if lstat(archive.path, &previous) == 0, previous.st_ino == (try LogArchive.inode(handle)) {
          try FileManager.default.removeItem(at: archive)
        }
        for (index, source) in try LogArchive.paths(for: url).reversed() {
          if index >= policy.count - 1 {
            try FileManager.default.removeItem(at: source)
          } else if rename(source.path, url.appendingPathExtension(String(index + 1)).path) != 0 {
            throw ComposeError("cannot rotate managed service output")
          }
        }
        if policy.count > 1, link(url.path, archive.path) != 0 {
          throw ComposeError("cannot archive managed service output")
        }
        guard rename(pending.path, url.path) == 0 else {
          if policy.count > 1 { _ = unlink(archive.path) }
          throw ComposeError("cannot reopen managed service output")
        }
        return next
      }
      if policy.compress == true && policy.count > 1 {
        do { try LogArchive.compress(archive) } catch {
          warn("cannot compress managed service output: \(error.localizedDescription)")
        }
      }
      length = 0
    }
    try handle.write(contentsOf: data)
    length += UInt64(data.count)
  }
}

private struct StartLog {
  private let url: URL
  private let policy: LogPolicy?
  private let token: UUID
  private let attributes: [String: String]?
  private var pending: URL?
  private var writer: LogWriter

  init(url: URL, policy: LogPolicy?, token: UUID, record: ContainerRecord) throws {
    self.url = url
    self.policy = policy
    self.token = token
    attributes = try policy?.metadata?.attributes(for: record)
    let staged = url.deletingLastPathComponent().appendingPathComponent(token.uuidString)
    writer = try LogWriter(url: staged, policy: nil)
    pending = staged
  }

  mutating func append(_ chunk: LogChunk) throws {
    var record = chunk
    record.attrs = attributes
    try writer.write(record)
  }

  static func split(
    _ bytes: Data, error: Bool, token: UUID, receive: (LogChunk) throws -> Void
  ) rethrows {
    let time = Date()
    var start = bytes.startIndex
    while start < bytes.endIndex {
      let newline = bytes[start...].firstIndex(of: 10)
      let end = newline.map { bytes.index(after: $0) } ?? bytes.endIndex
      try receive(LogChunk(time: time, error: error, bytes: bytes[start..<end], start: token))
      start = end
    }
  }

  static func chunks(_ bytes: Data, error: Bool, token: UUID) -> [LogChunk] {
    var chunks: [LogChunk] = []
    split(bytes, error: error, token: token) { chunks.append($0) }
    return chunks
  }

  mutating func activate() throws {
    guard let pending else { return }
    defer { discard() }
    try writer.handle.close()
    var active = try LogWriter(url: url, policy: policy)
    var staged = try LogReader(url: pending)
    try staged.read { try active.write($0) }
    writer = active
  }

  mutating func finish(exitCode: Int32?) throws {
    guard pending == nil else {
      discard()
      return
    }
    try writer.write(
      LogChunk(
        time: Date(), error: false, bytes: Data(), start: token, finished: true, exitCode: exitCode)
    )
  }

  mutating func discard() {
    guard let pending else { return }
    try? FileManager.default.removeItem(at: pending)
    self.pending = nil
  }
}

final class ServiceOutput: Sendable {
  private let drains = DispatchGroup()
  private let writer: Mutex<StartLog?>
  private let buffer: LogBuffer?
  private let token = UUID()
  private let diagnostics = Mutex(Data())
  private let input: ServiceInput?
  private let terminal: Bool
  private let disabled: Bool
  private let liveLock = Mutex(())
  private let directory: URL
  private let publication: FileHandle?

  convenience init(project: Project, record: ContainerRecord, settings: ServiceSettings) throws {
    try self.init(
      project: project, record: record, terminal: settings.terminal == true,
      interactive: settings.input == true, logging: settings.logging,
      disabled: settings.logging?.disabled == true)
  }

  convenience init(project: Project, record: ContainerRecord, mode: RunInput, logging: LogPolicy?)
    throws
  {
    let terminal =
      mode == .terminal || record.raw["configuration"]["initProcess"]["terminal"].bool == true
    try self.init(
      project: project, record: record, terminal: terminal, interactive: mode != .closed,
      logging: logging, disabled: logging?.disabled ?? true)
  }

  private init(
    project: Project, record: ContainerRecord, terminal: Bool, interactive: Bool,
    logging: LogPolicy?, disabled: Bool
  ) throws {
    self.terminal = terminal
    self.disabled = disabled
    directory = project.runtimeFiles(record.id)
    publication = try project.runOutputLock(record, publishing: true)
    input =
      try interactive ? ServiceInput(project: project, record: record, terminal: terminal) : nil
    buffer = logging?.bufferSize.map(LogBuffer.init)
    writer = Mutex(
      try disabled
        ? nil
        : StartLog(url: project.logFile(for: record), policy: logging, token: token, record: record)
    )
  }

  var interactive: Bool { input != nil }

  deinit { writer.withLock { $0?.discard() } }

  func run(_ child: Process) throws {
    let output = Pipe()
    let errors = Pipe()
    child.standardOutput = output
    child.standardError = errors
    child.standardInput = input?.handle ?? FileHandle.nullDevice
    try child.run()
    for (pipe, error) in [(output, false), (errors, true)] {
      drains.enter()
      Thread.detachNewThread { [self] in
        defer { drains.leave() }
        var lines = buffer.map { BufferedLogLines(limit: $0.limit) }
        func enqueue(_ bytes: Data) {
          let chunk = LogChunk(time: Date(), error: error, bytes: bytes, start: token)
          buffer?.append(chunk) { [self] next in save { try $0?.append(next) } }
        }
        while true {
          let data = pipe.fileHandleForReading.availableData
          if data.isEmpty { break }
          if error {
            diagnostics.withLock { bytes in
              if bytes.count < 4096 { bytes.append(data.prefix(4096 - bytes.count)) }
            }
          }
          deliver { StartLog.chunks(data, error: error, token: token) }
          if lines != nil {
            lines?.append(data, emit: enqueue)
          } else if !disabled {
            save { file in
              try StartLog.split(data, error: error, token: token) { try file?.append($0) }
            }
          }
        }
        lines?.finish(emit: enqueue)
      }
    }
  }

  private func deliver(_ chunks: () -> [LogChunk]) {
    liveLock.withLock { _ in
      do {
        try LiveLog.deliver(in: directory, start: token, chunks: chunks)
      } catch {
        warn("cannot deliver live service output: \(error.localizedDescription)")
      }
    }
  }

  private func save(_ write: (inout StartLog?) throws -> Void) {
    writer.withLock { file in
      do {
        try write(&file)
      } catch {
        file?.discard()
        file = nil
        warn("cannot save managed service output: \(error.localizedDescription)")
      }
    }
  }

  func markStarted(_ record: ContainerRecord, supervisor: UUID? = nil) throws {
    defer { try? publication?.close() }
    guard let identity = record.startIdentity else {
      throw ComposeError("Apple container did not report the start time for \(record.id)")
    }
    let observed = ObservedStart(
      instance: identity, input: input?.token, terminal: terminal,
      disabled: disabled, supervisor: supervisor, output: token, runID: record.labels[Label.runID])
    try writer.withLock { try $0?.activate() }
    try RuntimeFile(
      location: directory.appendingPathComponent("observed.json"),
      contents: JSONEncoder().encode(observed), mode: 0o600
    ).install()
  }

  func finish(exitCode: Int32? = nil) {
    try? publication?.close()
    drains.wait()
    input?.close()
    deliver {
      [
        LogChunk(
          time: Date(), error: false, bytes: Data(), start: token, finished: true,
          exitCode: exitCode)
      ]
    }
    buffer?.waitUntilDrained()
    writer.withLock { file in
      do {
        try file?.finish(exitCode: exitCode)
      } catch {
        warn("cannot finish managed service output: \(error.localizedDescription)")
      }
    }
  }

  var diagnostic: String {
    diagnostics.withLock { String(decoding: $0, as: UTF8.self) }
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
