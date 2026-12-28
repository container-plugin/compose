import Darwin
import Foundation
import Synchronization

struct TerminalProgress: Sendable {
  private static let active = Mutex<Session?>(nil)
  private let id: UUID

  static func begin(_ options: Options) -> Self? {
    guard !options.has("dry-run"), options.progressMode.rendersTTY(ansi: options.value("ansi")),
      isatty(STDERR_FILENO) == 1, ProcessInfo.processInfo.environment["TERM"] != "dumb"
    else { return nil }
    switch options.command {
    case "up":
      guard !options.has("watch"),
        options.has("detach") || options.has("no-start") || options.has("wait")
      else { return nil }
    case "create", "scale", "start", "restart", "stop", "kill", "rm", "down", "pause", "unpause",
      "pull", "push":
      break
    default:
      return nil
    }
    return active.withLock { session in
      guard session == nil else { return nil }
      let id = UUID()
      session = Session(id: id, command: options.command)
      return Self(id: id)
    }
  }

  func emit(_ event: ProgressEvent) -> Bool {
    Self.active.withLock { session in
      guard session?.id == id, session?.relinquished == false else { return false }
      session?.update(event)
      session?.paint()
      guard session?.relinquished == false else { return false }
      if session?.pending == 0 {
        session?.timer?.cancel()
        session?.timer = nil
      } else if session?.timer == nil {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler {
          Self.active.withLock { session in
            guard session?.id == id, session?.relinquished == false,
              session?.pending != 0
            else { return }
            session?.paint()
          }
        }
        session?.timer = timer
        timer.activate()
      }
      return true
    }
  }

  func finish() {
    Self.active.withLock { session in
      guard session?.id == id else { return }
      session?.timer?.cancel()
      session = nil
    }
  }

  static func relinquishForBuildTool() {
    active.withLock { $0?.relinquish() }
  }

  func relinquish() {
    Self.active.withLock { session in
      guard session?.id == id else { return }
      session?.relinquish()
    }
  }

  static func write(_ text: String, to output: FileHandle = .standardError) {
    active.withLock { session in
      if output.fileDescriptor == STDERR_FILENO || isatty(output.fileDescriptor) == 1 {
        session?.previous = nil
      }
      try? output.write(contentsOf: Data(text.utf8))
    }
  }

  private struct Session {
    struct RowID: Hashable {
      let id: String
      let parentID: String?
    }

    struct Row {
      var event: ProgressEvent
      var start: ContinuousClock.Instant
      var end: ContinuousClock.Instant?

      func line(columns: Int, now: ContinuousClock.Instant) -> String {
        let time = start.duration(to: end ?? now).components
        let tenths = time.attoseconds / 100_000_000_000_000_000
        let elapsed = "\(time.seconds).\(tenths)s"
        let status = event.text
        let marker: String
        switch event.status {
        case .working: marker = "-"
        case .done: marker = "+"
        case .warning, .error: marker = "!"
        }
        let suffix = " \(status) \(elapsed)"
        let indent = event.parentID == nil ? " " : "   "
        let budget = columns - indent.count - marker.count - suffix.count - 1
        guard budget > 0 else { return String("\(marker) \(status) \(elapsed)".prefix(columns)) }
        let name = event.id.count > budget ? String(event.id.prefix(budget - 1)) + "~" : event.id
        return "\(indent)\(marker) \(name) \(event.colored(status)) \(elapsed)"
      }
    }

    struct Frame {
      let width: Int
      let height: Int
      let lines: [String]
    }

    let id: UUID
    let command: String
    var order: [RowID] = []
    var rows: [RowID: Row] = [:]
    var pending = 0
    var completed = 0
    var previous: Frame?
    var timer: (any DispatchSourceTimer)?
    var relinquished = false

    mutating func relinquish() {
      relinquished = true
      timer?.cancel()
      timer = nil
    }

    mutating func update(_ event: ProgressEvent) {
      let now = ContinuousClock.now
      let key = RowID(id: event.id, parentID: event.parentID)
      if let previous = rows[key] {
        switch previous.event.status {
        case .working: pending -= 1
        case .done, .warning, .error: completed -= 1
        }
      } else if let parent = key.parentID,
        let index = order.lastIndex(where: {
          $0.parentID == parent || $0 == RowID(id: parent, parentID: nil)
        })
      {
        order.insert(key, at: index + 1)
      } else {
        order.append(key)
      }
      let start = rows[key]?.start ?? now
      if event.status == .working {
        pending += 1
        rows[key] = Row(event: event, start: start)
      } else {
        completed += 1
        rows[key] = Row(event: event, start: start, end: now)
      }
    }

    mutating func paint() {
      let foreground = tcgetpgrp(STDERR_FILENO)
      var size = winsize()
      guard foreground <= 0 || foreground == getpgrp(),
        ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0
      else {
        relinquish()
        return
      }
      let width = size.ws_col == 0 ? 80 : Int(size.ws_col)
      let height = size.ws_row == 0 ? 24 : Int(size.ws_row)
      let columns = max(0, width - 1)
      let available = max(0, height - 2)
      let visible = rows.count <= available ? available : max(0, available - 1)
      let now = ContinuousClock.now
      var lines = [String("[+] \(command) \(completed)/\(rows.count)".prefix(columns))]
      lines += order.prefix(visible).compactMap { rows[$0]?.line(columns: columns, now: now) }
      if available > 0, order.count > visible {
        lines.append(String(" ... \(order.count - visible) more".prefix(columns)))
      }

      var output = ""
      if let previous {
        if previous.width == width, previous.height == height {
          guard previous.lines != lines else { return }
          output = "\u{1B}[\(previous.lines.count)A\r"
        } else {
          // Resizing can reflow the previous frame. Start below it.
          output = "\r\n"
        }
      }
      output += lines.map { "\u{1B}[2K" + $0 + "\r\n" }.joined()
      do {
        try FileHandle.standardError.write(contentsOf: Data(output.utf8))
        previous = Frame(width: width, height: height, lines: lines)
      } catch {
        relinquish()
      }
    }
  }
}
