import Darwin
import Foundation

struct LogWindow {
  let bounds: OperationTimeRange
  let timestamps: Bool
  let tail: Int?
  let liveSince: Date?

  init(options: Options, liveSince: Date? = nil) throws {
    bounds = try OperationTimeRange(options: options)
    timestamps = options.has("timestamps")
    tail = options.value("tail").flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil }
    self.liveSince = liveSince
  }

  var requiresTimestamps: Bool { bounds.since != nil || bounds.until != nil || timestamps }

  func validateNativeOutput(for id: String) throws {
    if requiresTimestamps {
      throw ComposeError(
        "Apple container has no timestamped output for \(id). Start the service through Compose first"
      )
    }
  }
}

struct LogReader {
  private let url: URL?
  private let directory: ino_t?
  private let rotation: LogRotation?
  private let live: LiveLog?
  private var file: FileHandle
  private var partial = Data()
  private var previous: [LogArchive]
  private var reclaimed: UInt64?

  init(url: URL, fromEnd: Bool = false) throws {
    self.url = url
    directory = Self.directoryIdentity(url)
    live = nil
    let lock = try LogRotation(url: url, create: false)
    rotation = lock
    func openSnapshot() throws -> (FileHandle, [LogArchive]) {
      let file = try FileHandle(forReadingFrom: url)
      if fromEnd {
        try file.seekToEnd()
        return (file, [])
      }
      let inode = try LogArchive.inode(file)
      return (file, try Self.archives(for: url, excludingHardlinkTo: inode))
    }
    (file, previous) =
      try lock.map { try $0.withLock(LOCK_SH, openSnapshot) } ?? openSnapshot()
  }

  init(live: LiveLog) {
    url = nil
    directory = nil
    rotation = nil
    self.live = live
    file = live.handle
    previous = []
    reclaimed = 0
  }

  mutating func read(_ receive: (LogChunk) throws -> Void) throws {
    let next = try nextSnapshot()
    while let older = previous.popLast() {
      try drain(older, receive)
    }
    try drain(file, receive)
    if let (archives, latest) = next {
      partial.removeAll()
      for archive in archives.reversed() { try drain(archive, receive) }
      file = latest
      try drain(file, receive)
    }
  }

  private static func directoryIdentity(_ url: URL) -> ino_t? {
    var info = stat()
    return lstat(url.deletingLastPathComponent().path, &info) == 0 ? info.st_ino : nil
  }

  var current: Bool {
    guard let url else { return true }
    return directory == Self.directoryIdentity(url)
  }

  private func nextSnapshot() throws -> ([LogArchive], FileHandle)? {
    guard let url, current else { return nil }
    let inode = try LogArchive.inode(file)
    func snapshot() throws -> ([LogArchive], FileHandle)? {
      var latest = stat()
      guard lstat(url.path, &latest) == 0, latest.st_ino != inode else { return nil }
      let archives = try Self.archives(for: url, excludingHardlinkTo: latest.st_ino)
      return (Array(archives.prefix { $0.inode != inode }), try FileHandle(forReadingFrom: url))
    }
    if let rotation { return try rotation.withLock(LOCK_SH, snapshot) }
    return try snapshot()
  }

  private static func archives(for url: URL, excludingHardlinkTo active: ino_t) throws
    -> [LogArchive]
  {
    try LogArchive.paths(for: url).compactMap { _, path in
      let archive = try LogArchive(url: path)
      return !archive.compressed && archive.inode == active ? nil : archive
    }
  }

  private mutating func drain(
    _ archive: LogArchive, _ receive: (LogChunk) throws -> Void
  ) throws {
    if archive.compressed {
      let decoder = JSONDecoder()
      try archive.inflate { bytes in try consume(bytes, decoder: decoder, receive: receive) }
    } else {
      try drain(archive.handle, receive)
    }
    partial.removeAll()
  }

  private mutating func drain(_ handle: FileHandle, _ receive: (LogChunk) throws -> Void) throws {
    var offset = try handle.offset()
    let end = try handle.seekToEnd()
    try handle.seek(toOffset: offset)
    let decoder = JSONDecoder()
    while offset < end, let bytes = try handle.read(upToCount: Int(min(end - offset, 65536))),
      !bytes.isEmpty
    {
      offset += UInt64(bytes.count)
      try consume(bytes, decoder: decoder, receive: receive)
      reclaimLiveOutput(through: offset)
    }
  }

  private mutating func consume(
    _ bytes: Data, decoder: JSONDecoder, receive: (LogChunk) throws -> Void
  ) throws {
    partial.append(bytes)
    while let newline = partial.firstIndex(of: 10) {
      let record = partial[..<newline]
      try receive(decoder.decode(LogChunk.self, from: record))
      partial.removeSubrange(...newline)
    }
  }

  private mutating func reclaimLiveOutput(through offset: UInt64) {
    guard let reclaimed, let live, let blockSize = live.blockSize else { return }
    let end = offset - offset % blockSize
    guard end > reclaimed else { return }
    var hole = fpunchhole_t(
      fp_flags: 0, reserved: 0, fp_offset: off_t(reclaimed), fp_length: off_t(end - reclaimed))
    // Append offsets stay stable. Only the blocks this reader has already copied are released.
    self.reclaimed = fcntl(live.handle.fileDescriptor, F_PUNCHHOLE, &hole) == 0 ? end : nil
  }

}

struct ManagedLog {
  let id: String
  private let scheduled: ContainerRecord?
  private var reader: LogReader
  private var lines: LogLines
  var current: Bool { reader.current }

  func isSupervised(in project: Project) -> Bool {
    scheduled.map(project.isLogSupervised) ?? project.isSupervised(id)
  }

  init(
    project: Project, record: ContainerRecord, prefix: String, window: LogWindow, following: Bool
  ) throws {
    id = record.id
    scheduled = record.scheduled ? record : nil
    reader = try LogReader(
      url: project.logFile(for: record), fromEnd: window.tail == 0 && !following)
    lines = LogLines(prefix: Data(prefix.utf8), window: window)
  }

  init(id: String, live: LiveLog, prefix: String, window: LogWindow) {
    self.id = id
    scheduled = nil
    reader = LogReader(live: live)
    lines = LogLines(prefix: Data(prefix.utf8), window: window)
  }

  mutating func read(final: Bool, write: (Data, Bool) throws -> Void) throws {
    try reader.read { chunk in try lines.append(chunk, write: write) }
    if final { try lines.flush(write: write) }
    try lines.finishSnapshot(write: write)
  }
}

private struct LogLines {
  let prefix: Data
  let window: LogWindow
  var partial: [Bool: Data] = [:]
  var times: [Bool: Date] = [:]
  var buffered: ArraySlice<(Data, Date, Bool)> = []
  var snapshot = true
  var start: UUID?

  mutating func append(_ chunk: LogChunk, write: (Data, Bool) throws -> Void) throws {
    if let since = window.liveSince, chunk.time < since { return }
    if start != chunk.start {
      try flush(write: write)
      start = chunk.start
    }
    if chunk.finished == true {
      try flush(write: write)
      return
    }
    let stream = chunk.error
    var line = partial.removeValue(forKey: stream) ?? Data()
    times.removeValue(forKey: stream)
    line.append(chunk.bytes)
    while let newline = line.firstIndex(of: 10) {
      try emit(Data(line[...newline]), at: chunk.time, error: stream, write: write)
      line.removeSubrange(...newline)
    }
    if !line.isEmpty {
      partial[stream] = line
      times[stream] = chunk.time
    }
  }

  mutating func flush(write: (Data, Bool) throws -> Void) throws {
    for (stream, time) in times.sorted(by: { $0.value < $1.value }) {
      guard let data = partial[stream] else { continue }
      try emit(data + Data([10]), at: time, error: stream, write: write)
    }
    partial.removeAll()
    times.removeAll()
  }

  mutating func finishSnapshot(write: (Data, Bool) throws -> Void) throws {
    guard snapshot else { return }
    for (line, time, error) in buffered {
      try writeLine(line, at: time, error: error, write: write)
    }
    buffered = []
    snapshot = false
  }

  private mutating func emit(
    _ line: Data, at time: Date, error: Bool, write: (Data, Bool) throws -> Void
  ) throws {
    if snapshot, let count = window.tail {
      buffered.append((line, time, error))
      if buffered.count > count { buffered.removeFirst() }
      return
    }
    try writeLine(line, at: time, error: error, write: write)
  }

  private func writeLine(
    _ line: Data, at time: Date, error: Bool, write: (Data, Bool) throws -> Void
  ) throws {
    guard window.bounds.includes(OperationTimestamp(time)) else { return }
    var data = prefix
    if window.timestamps {
      let seconds = floor(time.timeIntervalSinceReferenceDate)
      let whole = Date(timeIntervalSinceReferenceDate: seconds).ISO8601Format().dropLast()
      let fraction = Int((time.timeIntervalSinceReferenceDate - seconds) * 1_000_000_000)
      let nanos = String(format: "%09d", fraction)
      data.append(contentsOf: "\(whole).\(nanos)Z ".utf8)
    }
    data.append(line)
    try write(data, error)
  }
}
