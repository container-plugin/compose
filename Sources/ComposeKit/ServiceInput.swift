import Darwin
import Foundation

extension Options {
  var runTerminal: Bool {
    if specified("tty") { return has("tty") }
    if specified("no-TTY") { return !has("no-TTY") }
    return isatty(STDOUT_FILENO) == 1 && (specified("interactive") || isatty(STDIN_FILENO) == 1)
  }

  var runInput: RunInput {
    if has("interactive=false") { return .closed }
    return runTerminal ? .terminal : .pipe
  }
}

enum RunInput: String {
  case closed, pipe, terminal
}

extension ContainerRecord {
  var closesInputOnEOF: Bool { oneOff && !scheduled }
}

final class ServiceInput: Sendable {
  let token: UUID
  let handle: FileHandle
  private let path: String
  private let reader: FileHandle
  private let master: FileHandle?
  private let keeper: DispatchSourceFileSystemObject?

  init(project: Project, record: ContainerRecord, terminal: Bool) throws {
    let id = record.id
    token = UUID()
    try FileManager.default.createDirectory(
      at: project.runtimeFiles(id), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    path = project.inputFile(id, token).path
    guard mkfifo(path, 0o600) == 0 else {
      throw ComposeError("cannot prepare input for \(id)")
    }
    let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else {
      unlink(path)
      throw ComposeError("cannot open input for \(id)")
    }
    reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    if terminal {
      keeper = nil
      var parent: Int32 = -1
      var child: Int32 = -1
      var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
      guard openpty(&parent, &child, nil, nil, &size) == 0 else {
        unlink(path)
        throw ComposeError("cannot allocate a terminal for \(id)")
      }
      let writer = FileHandle(fileDescriptor: parent, closeOnDealloc: true)
      master = writer
      handle = FileHandle(fileDescriptor: child, closeOnDealloc: true)
      reader.readabilityHandler = { input in
        let bytes = input.availableData
        do {
          try writer.write(contentsOf: bytes)
        } catch {
          input.readabilityHandler = nil
        }
      }
    } else if record.closesInputOnEOF {
      // Apple start observes EOF on an anonymous pipe but can miss the last FIFO writer closing.
      let input = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      guard input >= 0 else {
        unlink(path)
        throw ComposeError("cannot open one-off input for \(id)")
      }
      master = nil
      let source = FileHandle(fileDescriptor: input, closeOnDealloc: true)
      let pipe = Pipe()
      handle = pipe.fileHandleForReading
      Thread.detachNewThread { [writer = pipe.fileHandleForWriting] in
        defer { try? writer.close() }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
          let count = Darwin.read(source.fileDescriptor, &buffer, buffer.count)
          if count == 0 { return }
          if count < 0 {
            if errno == EINTR { continue }
            warn("cannot read one-off input for \(id): \(String(cString: strerror(errno)))")
            return
          }
          do {
            try writer.write(contentsOf: buffer.prefix(count))
          } catch {
            let failure = error as NSError
            let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
            if cause.domain != NSPOSIXErrorDomain || cause.code != Int(EPIPE) {
              warn("cannot relay one-off input for \(id): \(error.localizedDescription)")
            }
            return
          }
        }
      }
      let removal = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd, eventMask: .delete, queue: .global())
      keeper = removal
      removal.setEventHandler { [weak self] in self?.keeper?.cancel() }
      removal.setCancelHandler { [reader] in try? reader.close() }
      let ready = DispatchSemaphore(value: 0)
      removal.setRegistrationHandler { ready.signal() }
      removal.activate()
      ready.wait()
    } else {
      keeper = nil
      master = nil
      handle = reader
    }
  }

  func close() {
    unlink(path)
    if let keeper {
      keeper.cancel()
    } else {
      reader.readabilityHandler = nil
      try? reader.close()
    }
    try? master?.close()
    if handle !== reader { try? handle.close() }
  }

  deinit { close() }
}

struct DetachKeys {
  let keys: [UInt8]
  private var matched: [UInt8] = []

  init(_ sequence: String?) throws {
    let raw =
      sequence.flatMap { $0.isEmpty ? nil : $0 }
      ?? DockerCLIConfig.read()?.detachKeys.flatMap { $0.isEmpty ? nil : $0 }
      ?? "ctrl-p,ctrl-q"
    keys = try raw.utf8.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false).map {
      key in
      if key.count == 1, let byte = key.first { return byte }
      let token = String(decoding: key, as: UTF8.self)
      if token == "DEL" { return 127 }
      if token.hasPrefix("ctrl-"), key.count == 6, let byte = key.last {
        switch byte {
        case 97...122: return byte - 96
        case 64, 91...95: return byte - 64
        default: break
        }
      }
      throw ComposeError("invalid detach keys (\(raw)): Unknown character: '\(token)'")
    }
  }

  mutating func filter(_ input: Data) -> (Data, Bool) {
    var data = Data()
    for byte in input {
      matched.append(byte)
      while !keys.starts(with: matched) {
        data.append(matched.removeFirst())
      }
      if matched == keys { return (data, true) }
    }
    return (data, false)
  }

  mutating func finish() -> Data {
    defer { matched.removeAll() }
    return Data(matched)
  }
}

final class AttachedInput {
  private var fd: Int32
  private let terminal: Bool
  private let closeOnEOF: URL?
  private var original: termios?
  private var pending = Data()
  private var eof = false
  private var detaching = false
  var active: Bool { !eof || !pending.isEmpty }

  init?(file: URL, terminal: Bool, record: ContainerRecord) throws {
    self.terminal = terminal
    closeOnEOF = record.closesInputOnEOF && !terminal ? file : nil
    fd = open(file.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, errno == ENOENT, closeOnEOF != nil { return nil }
    guard fd >= 0 else { throw ComposeError("the service input channel is no longer available") }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else {
      Darwin.close(fd)
      throw ComposeError("invalid service input channel")
    }
    _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    if terminal {
      var attributes = termios()
      if tcgetattr(STDIN_FILENO, &attributes) == 0 {
        original = attributes
        cfmakeraw(&attributes)
        if tcsetattr(STDIN_FILENO, TCSANOW, &attributes) != 0 {
          Darwin.close(fd)
          throw ComposeError("cannot put terminal into raw mode")
        }
      }
    }
  }

  func close() {
    guard fd >= 0 else { return }
    if var original { tcsetattr(STDIN_FILENO, TCSANOW, &original) }
    Darwin.close(fd)
    fd = -1
  }

  func pump(keys: inout DetachKeys) throws -> Bool {
    var descriptor = pollfd(
      fd: pending.isEmpty ? STDIN_FILENO : fd, events: Int16(pending.isEmpty ? POLLIN : POLLOUT),
      revents: 0)
    let result = poll(&descriptor, 1, 60)
    if result < 0 && errno != EINTR { throw ComposeError("cannot poll service input") }
    guard result > 0 else { return false }
    if pending.isEmpty {
      var buffer = [UInt8](repeating: 0, count: 8192)
      let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
      if count < 0 {
        if errno == EAGAIN || errno == EINTR { return false }
        throw ComposeError("cannot read standard input")
      }
      if count == 0 {
        eof = true
        if let closeOnEOF {
          guard unlink(closeOnEOF.path) == 0 || errno == ENOENT else {
            throw ComposeError("cannot close one-off input")
          }
          close()
        } else if terminal {
          pending = keys.finish()
        }
      } else if terminal {
        (pending, detaching) = keys.filter(Data(buffer.prefix(count)))
      } else {
        pending = Data(buffer.prefix(count))
      }
    }
    if !pending.isEmpty {
      let count = pending.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
      if count < 0 {
        if errno == EAGAIN || errno == EINTR { return false }
        if errno == EPIPE {
          pending.removeAll()
          eof = true
          return false
        }
        throw ComposeError("failed to send input to the service")
      }
      pending.removeFirst(count)
    }
    return detaching && pending.isEmpty
  }
}
