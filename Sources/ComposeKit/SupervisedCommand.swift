import CommandProcess
import Darwin
import Foundation
import Synchronization

extension AppleCLI {
  func supervisionJSON(_ arguments: [String], timeout: Double? = nil, check: () throws -> Void)
    throws -> Value
  {
    let operation = arguments[0]
    guard
      let result = try SupervisedCommand.capture(
        process(arguments), timeout: timeout, check: check)
    else {
      throw ComposeError("container \(operation) exceeded its supervision timeout")
    }
    guard result.status == 0 else {
      let detail = String(decoding: result.diagnostics, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw ComposeError(
        detail.isEmpty ? "container \(operation) exited with status \(result.status)" : detail,
        code: result.status)
    }
    do {
      return try Value.parseJSON(String(decoding: result.output, as: UTF8.self))
    } catch {
      throw ComposeError("invalid JSON from container \(operation): \(error.localizedDescription)")
    }
  }

  func supervisionInventory(timeout: Double? = nil, check: () throws -> Void) throws
    -> [ContainerRecord]
  {
    guard
      case .array(let records) = try supervisionJSON(
        ["list", "--all", "--format", "json"], timeout: timeout, check: check)
    else {
      throw ComposeError("expected a JSON array from container list")
    }
    return try records.map(ContainerRecord.init)
  }
}

struct SupervisedCommand {
  typealias Receiver = (Data, () throws -> Void) throws -> Void

  let status: Int32
  let output: Data
  let diagnostics: Data

  static func capture(
    _ command: Process, outputLimit: Int? = nil, timeout: Double? = nil,
    discardOutput: Bool = false, input: FileHandle? = nil,
    stdout: FileHandle? = nil, stderr: FileHandle? = nil,
    receive: Receiver? = nil, receiveErrors: Receiver? = nil,
    cancellation: WatchCancellation? = nil,
    interruptible: Bool = true, check: () throws -> Void = {}
  ) throws -> Self? {
    try check()
    let output =
      try stdout == nil ? OutputPipe(limit: discardOutput ? 0 : outputLimit, receive: receive) : nil
    let errors: OutputPipe?
    if let receiveErrors {
      errors = try OutputPipe(limit: 0, receive: receiveErrors)
    } else {
      errors =
        try stderr == nil && outputLimit == nil && receive == nil ? OutputPipe(limit: 4096) : nil
    }
    guard let outputWriter = stdout ?? output?.writer else { throw failure(EBADF) }
    func launch() throws -> ProcessGroup {
      try ProcessGroup(
        command, input: input, output: outputWriter,
        errors: stderr ?? errors?.writer ?? outputWriter)
    }
    let group = try cancellation.map { try $0.admit(launch) } ?? launch()
    defer { group.stop() }
    try output?.writer.close()
    try errors?.writer.close()
    let pipes = [output, errors].compactMap { $0 }
    let exit = try wait(for: group, pipes: pipes, timeout: timeout) {
      if interruptible {
        try cancellation?.check()
        try check()
      }
    }
    guard let exit else { return nil }
    return Self(
      status: exit.code, output: output?.data ?? Data(), diagnostics: errors?.data ?? Data())
  }

  static func runInitStep(
    _ command: Process, cli: AppleCLI, output: HookOutput, launched: inout Bool,
    check: () throws -> Void
  ) throws -> Int32 {
    let stdout = try OutputPipe(limit: 0, receive: output.stdout.receive)
    let stderr = try OutputPipe(limit: 0, receive: output.stderr.receive)
    try check()
    let group = try cli.admitWatchCommand {
      try cli.checkInterruption()
      return try ProcessGroup(command, output: stdout.writer, errors: stderr.writer)
    }
    launched = true
    defer { group.stop() }
    try stdout.writer.close()
    try stderr.writer.close()
    func checkInitStep() throws {
      try cli.watchCancellation?.check()
      try cli.checkInterruption()
      try check()
    }
    do {
      let exit = try wait(for: group, pipes: [stdout, stderr], timeout: nil, check: checkInitStep)
      guard let exit else { throw ComposeError("pre_start runner timed out") }
      try output.finish(check: checkInitStep)
      return exit.code
    } catch {
      output.cancel()
      let signal = (error as? ComposeError)?.code == 128 + SIGINT ? SIGINT : SIGTERM
      group.interrupt(signal, grace: .seconds(2))
      throw error
    }
  }

  private static func wait(
    for group: ProcessGroup, pipes: [OutputPipe], timeout: Double?, check: () throws -> Void
  ) throws -> ProcessGroup.Exit? {
    let deadline = timeout.map { DispatchTime.now() + $0 }
    while true {
      try check()
      if let exit = try group.pollExit() {
        for pipe in pipes { try pipe.drain(check: check) }
        return exit
      }
      if let deadline, DispatchTime.now() >= deadline { return nil }
      try readAvailable(pipes, check: check)
    }
  }

  private static func readAvailable(_ pipes: [OutputPipe], check: () throws -> Void) throws {
    var readable = pipes.filter { !$0.ended }.map {
      pollfd(fd: $0.reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    }
    if poll(&readable, nfds_t(readable.count), 40) < 0 && errno != EINTR {
      throw failure(errno)
    }
    for pipe in pipes where !pipe.ended { _ = try pipe.readChunk(check: check) }
  }

  private static func failure(_ code: Int32) -> ComposeError {
    ComposeError("cannot supervise native command: \(String(cString: strerror(code)))")
  }

  private final class OutputPipe {
    let pipe = Pipe()
    private let limit: Int?
    private let receive: Receiver?
    private(set) var data = Data()
    private(set) var ended = false
    var reader: FileHandle { pipe.fileHandleForReading }
    var writer: FileHandle { pipe.fileHandleForWriting }

    init(limit: Int?, receive: Receiver? = nil) throws {
      self.limit = limit
      self.receive = receive
      let fd = reader.fileDescriptor
      guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw failure(errno) }
    }

    func readChunk(upTo count: Int = 16 * 1024, check: () throws -> Void) throws -> Int {
      var bytes = [UInt8](repeating: 0, count: min(count, 16 * 1024))
      var size: Int
      repeat {
        size = read(reader.fileDescriptor, &bytes, bytes.count)
      } while size < 0 && errno == EINTR
      if size > 0 {
        let chunk = bytes.prefix(size)
        try receive?(Data(chunk), check)
        if limit != 0 {
          data.append(contentsOf: chunk)
          if let limit, data.count > limit { data.removeFirst(data.count - limit) }
        }
        return size
      } else if size == 0 {
        ended = true
      } else if errno != EAGAIN {
        throw failure(errno)
      }
      return 0
    }

    func drain(check: () throws -> Void) throws {
      guard !ended else { return }
      var info = Darwin.stat()
      guard fstat(reader.fileDescriptor, &info) == 0 else { throw failure(errno) }
      var available = Int(info.st_size)
      while available > 0 {
        try check()
        let size = try readChunk(upTo: available, check: check)
        guard size > 0 else { break }
        available -= size
      }
    }
  }
}

struct AttachedProcessIdentity: Equatable {
  let pid: pid_t
  let group: pid_t
  let seconds: UInt64
  let microseconds: UInt64

  init?(_ process: Process) {
    guard process.isRunning else { return nil }
    self.init(pid: process.processIdentifier)
  }

  private init?(pid: pid_t) {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
      info.pbi_ppid == UInt32(getpid())
    else { return nil }
    self.pid = pid
    group = pid_t(info.pbi_pgid)
    seconds = info.pbi_start_tvsec
    microseconds = info.pbi_start_tvusec
  }

  func stop() {
    guard self == Self(pid: pid), kill(group == pid ? -pid : pid, SIGKILL) == 0 else { return }
    // Foundation can still be waiting for its exit notification after the child is gone.
    let deadline = DispatchTime.now() + .seconds(2)
    let poll = DispatchSemaphore(value: 0)
    while self == Self(pid: pid), DispatchTime.now() < deadline {
      _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(10)))
    }
  }
}

final class AttachedIO {
  private var input: termios?
  private var output: termios?
  private var foreground: pid_t?
  private var diagnostics: AttachedDiagnostics?
  private var restoreBlockingInput = fcntl(STDIN_FILENO, F_GETFL) & O_NONBLOCK == 0

  init(_ child: Process, terminal: Bool, interactive: Bool, pipeDiagnostics: Bool) throws {
    if terminal, interactive, isatty(STDIN_FILENO) == 1 {
      input = try Self.settings(STDIN_FILENO)
    }
    if pipeDiagnostics, isatty(STDERR_FILENO) == 1 {
      diagnostics = try AttachedDiagnostics(child)
    }
    do {
      if terminal, isatty(STDOUT_FILENO) == 1 {
        var attributes = try Self.settings(STDOUT_FILENO)
        output = attributes
        // The guest PTY already processes output. Apple's raw mode re-enables OPOST,
        // so clear the output transformations themselves before the child takes over.
        attributes.c_oflag = 0
        guard tcsetattr(STDOUT_FILENO, TCSANOW, &attributes) == 0 else {
          throw ComposeError(
            "cannot configure terminal output: \(String(cString: strerror(errno)))")
        }
      }
    } catch {
      finish()
      throw error
    }
  }

  private static func settings(_ descriptor: Int32) throws -> termios {
    var attributes = termios()
    guard tcgetattr(descriptor, &attributes) == 0 else {
      throw ComposeError("cannot read terminal settings: \(String(cString: strerror(errno)))")
    }
    return attributes
  }

  func handoff(to child: Process) throws {
    guard input != nil, tcgetpgrp(STDIN_FILENO) == getpgrp(),
      let owner = AttachedProcessIdentity(child), owner.group == owner.pid
    else { return }
    // Foundation launches the Apple client in its own process group.
    guard tcsetpgrp(STDIN_FILENO, owner.group) == 0 else {
      let failure = errno
      if owner != AttachedProcessIdentity(child) { return }
      owner.stop()
      throw ComposeError("cannot hand off terminal: \(String(cString: strerror(failure)))")
    }
    foreground = owner.group
    // The client may have attempted tcsetattr or read before the handoff.
    kill(owner.pid, SIGCONT)
  }

  func finish() {
    var mask = sigset_t()
    var previous = sigset_t()
    sigemptyset(&mask)
    sigaddset(&mask, SIGTTOU)
    pthread_sigmask(SIG_BLOCK, &mask, &previous)
    defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
    if let foreground {
      let current = tcgetpgrp(STDIN_FILENO)
      if current == foreground || (current > 0 && kill(-current, 0) == -1 && errno == ESRCH) {
        _ = tcsetpgrp(STDIN_FILENO, getpgrp())
      }
      self.foreground = nil
    }
    if restoreBlockingInput {
      // Apple's ProcessIO sets O_NONBLOCK on the caller's shared input descriptor.
      let flags = fcntl(STDIN_FILENO, F_GETFL)
      if flags != -1, flags & O_NONBLOCK != 0 {
        _ = fcntl(STDIN_FILENO, F_SETFL, flags & ~O_NONBLOCK)
      }
      restoreBlockingInput = false
    }
    diagnostics?.finish()
    diagnostics = nil
    if var output {
      _ = tcsetattr(STDOUT_FILENO, TCSANOW, &output)
      self.output = nil
    }
    if var input {
      _ = tcsetattr(STDIN_FILENO, TCSANOW, &input)
      self.input = nil
    }
  }
}

private final class AttachedDiagnostics: Sendable {
  private let source: any DispatchSourceRead
  private let closed = DispatchSemaphore(value: 0)

  init(_ child: Process) throws {
    let pipe = Pipe()
    let reader = pipe.fileHandleForReading
    let fd = reader.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
      throw ComposeError("cannot configure diagnostics pipe: \(String(cString: strerror(errno)))")
    }
    source = DispatchSource.makeReadSource(
      fileDescriptor: fd, queue: DispatchQueue(label: "compose.attached-diagnostics"))
    source.setEventHandler { [weak self] in
      let length = Self.forward(fd, count: 16 * 1024)
      if length == 0 || (length < 0 && errno != EAGAIN) { self?.source.cancel() }
    }
    source.setCancelHandler { [closed] in
      // Flush the exited client's bytes without waiting for an inherited writer's EOF.
      var info = Darwin.stat()
      if fstat(fd, &info) == 0 {
        var available = Int(info.st_size)
        while available > 0 {
          let length = Self.forward(fd, count: min(available, 16 * 1024))
          guard length > 0 else { break }
          available -= length
        }
      }
      try? reader.close()
      closed.signal()
    }
    // Apple emits cursor controls on terminal stderr even with --progress none.
    child.standardError = pipe
    source.activate()
  }

  func finish() {
    source.cancel()
    closed.wait()
  }

  private static func forward(_ fd: Int32, count: Int) -> Int {
    var bytes = [UInt8](repeating: 0, count: count)
    var length: Int
    repeat { length = Darwin.read(fd, &bytes, bytes.count) } while length < 0 && errno == EINTR
    if length > 0 { try? FileHandle.standardError.write(contentsOf: bytes.prefix(length)) }
    return length
  }
}

final class AttachedRun {
  let process: Process
  private struct Interruption {
    let number: Int32
    let deadline: ContinuousClock.Instant
  }

  private let pending = Mutex<Interruption?>(nil)
  private let queue = DispatchQueue(label: "compose.attached-run")
  private let finished = DispatchSemaphore(value: 0)
  private var sources: [(any DispatchSourceSignal, sig_t?)] = []

  init(_ process: Process) {
    self.process = process
    process.terminationHandler = { [finished] _ in finished.signal() }
    for number in [SIGINT, SIGTERM] {
      let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
      let ready = DispatchSemaphore(value: 0)
      source.setRegistrationHandler { ready.signal() }
      source.setEventHandler { [weak self] in
        self?.pending.withLock { interruption in
          if let owner = AttachedProcessIdentity(process) {
            kill(owner.pid, number)
          }
          if interruption == nil {
            interruption = Interruption(number: number, deadline: .now + .seconds(2))
          }
        }
      }
      source.activate()
      ready.wait()
      sources.append((source, signal(number, { _ in })))
    }
  }

  func close() {
    for (source, previous) in sources {
      source.cancel()
      signal(Int32(source.handle), previous)
    }
    queue.sync {}
  }

  var isActive: Bool {
    process.isRunning && pending.withLock { $0 == nil }
  }

  func checkInterruption() throws {
    if let interruption = pending.withLock({ $0 }) {
      throw ComposeError("", code: 128 + interruption.number)
    }
  }

  func launch() throws {
    try pending.withLock { interruption in
      if let interruption { throw ComposeError("", code: 128 + interruption.number) }
      try process.run()
    }
  }

  func wait(check: () throws -> Void) throws {
    let owner = AttachedProcessIdentity(process)
    do {
      while process.isRunning {
        try check()
        if let interruption = pending.withLock({ $0 }),
          .now >= interruption.deadline
        {
          owner?.stop()
          throw ComposeError("", code: 128 + interruption.number)
        }
        _ = finished.wait(timeout: .now() + .milliseconds(100))
      }
      process.waitUntilExit()
    } catch {
      if let owner, owner == AttachedProcessIdentity(process) {
        kill(owner.pid, SIGTERM)
        if finished.wait(timeout: .now() + .seconds(2)) == .timedOut { owner.stop() }
      }
      throw error
    }
  }
}
