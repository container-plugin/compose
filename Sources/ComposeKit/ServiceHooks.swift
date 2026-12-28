import CommandProcess
import Darwin
import Foundation

struct HookOutput {
  final class Stream {
    private static let byteLimit = 2048
    private static let lineLimit = 10
    private var destination: FileHandle?
    private var forwarder: Forwarder?
    private let keepTail: Bool
    private var pending = Data()
    private var lines: [String] = []

    init(destination: FileHandle?, keepTail: Bool) {
      self.destination = destination
      self.keepTail = keepTail
    }

    func receive(_ bytes: Data, check: () throws -> Void) throws {
      if let destination {
        if forwarder == nil { forwarder = try Forwarder(destination) }
        if try forwarder?.send(bytes, check: check) == false {
          self.destination = nil
          forwarder = nil
        }
      }
      guard keepTail else { return }
      var rest = bytes[...]
      while !rest.isEmpty {
        let end = rest.firstIndex(of: 10) ?? rest.endIndex
        pending.append(rest[..<end].suffix(Self.byteLimit))
        if pending.count > Self.byteLimit { pending.removeFirst(pending.count - Self.byteLimit) }
        guard end != rest.endIndex else { return }
        if let line = currentLine {
          lines.append(line)
          if lines.count > Self.lineLimit { lines.removeFirst() }
        }
        pending.removeAll(keepingCapacity: true)
        rest = rest[rest.index(after: end)...]
      }
    }

    func finish(check: () throws -> Void) throws {
      defer { forwarder = nil }
      try forwarder?.finish(check: check)
    }

    func cancel() { forwarder = nil }

    private var currentLine: String? {
      let text = String(decoding: pending.drop(while: { $0 & 0xc0 == 0x80 }), as: UTF8.self)
      guard let visible = text.split(separator: "\r").last,
        !visible.allSatisfy(\.isWhitespace)
      else { return nil }
      return String(visible)
    }

    var tail: String {
      var result = lines
      if let line = currentLine { result.append(line) }
      let text = result.suffix(Self.lineLimit).joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let bytes = text.utf8.suffix(Self.byteLimit).drop(while: { $0 & 0xc0 == 0x80 })
      return String(decoding: bytes, as: UTF8.self)
    }
  }

  private final class Forwarder {
    private let writer: FileHandle
    private let process: ProcessGroup

    init(_ destination: FileHandle) throws {
      let command = try AppleCLI().process([
        NativeCommand.forwardHookOutput.rawValue, String(getpid()),
      ])
      let pipe = Pipe()
      let reader = pipe.fileHandleForReading
      defer { try? reader.close() }
      let writer = pipe.fileHandleForWriting
      let fd = writer.fileDescriptor
      let flags = fcntl(fd, F_GETFL)
      guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
        fcntl(fd, F_SETNOSIGPIPE, 1) == 0
      else {
        throw ComposeError("cannot forward hook output: \(String(cString: strerror(errno)))")
      }
      process = try ProcessGroup(command, input: reader, output: destination, errors: .nullDevice)
      self.writer = writer
    }

    func send(_ data: Data, check: () throws -> Void) throws -> Bool {
      try data.withUnsafeBytes { try HookOutput.write($0, to: writer.fileDescriptor, check: check) }
    }

    func finish(check: () throws -> Void) throws {
      try writer.close()
      let poll = DispatchSemaphore(value: 0)
      while try process.pollExit() == nil {
        try check()
        _ = poll.wait(timeout: .now() + .milliseconds(40))
      }
    }
  }

  static func forward(parent: pid_t) -> Int32 {
    let owner = DispatchSource.makeProcessSource(
      identifier: parent, eventMask: .exit, queue: .global())
    let ready = DispatchSemaphore(value: 0)
    owner.setRegistrationHandler { ready.signal() }
    owner.setEventHandler { _exit(1) }
    owner.activate()
    ready.wait()
    defer { owner.cancel() }
    guard getppid() == parent else { return 1 }

    signal(SIGPIPE, SIG_IGN)
    var storage = [UInt8](repeating: 0, count: 16 * 1024)
    return storage.withUnsafeMutableBytes { buffer in
      while true {
        let count = Darwin.read(STDIN_FILENO, buffer.baseAddress, buffer.count)
        if count == 0 { return 0 }
        if count < 0 && errno == EINTR { continue }
        guard count > 0,
          write(UnsafeRawBufferPointer(rebasing: buffer[..<count]), to: STDOUT_FILENO, check: {})
        else { return 1 }
      }
    }
  }

  private static func write(_ bytes: UnsafeRawBufferPointer, to fd: Int32, check: () throws -> Void)
    rethrows -> Bool
  {
    guard let start = bytes.baseAddress else { return true }
    var offset = 0
    while offset < bytes.count {
      let size = Darwin.write(fd, start.advanced(by: offset), bytes.count - offset)
      if size > 0 {
        offset += size
      } else if size < 0 && errno == EAGAIN {
        try check()
        var output = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if poll(&output, 1, 40) < 0 && errno != EINTR { return false }
      } else if size == 0 || errno != EINTR {
        return false
      }
    }
    return true
  }

  let stdout: Stream
  let stderr: Stream

  init(options: Options, forwardOutput: Bool = false) {
    let forward =
      (forwardOutput || options.command == "up") && !options.has("detach") && !options.has("wait")
    let json = options.progressMode == .json
    stdout = Stream(destination: forward ? .standardOutput : nil, keepTail: !json)
    stderr = json ? stdout : Stream(destination: forward ? .standardError : nil, keepTail: true)
  }

  func finish(check: () throws -> Void) throws {
    try stdout.finish(check: check)
    if stderr !== stdout { try stderr.finish(check: check) }
  }

  func cancel() {
    stdout.cancel()
    stderr.cancel()
  }

  var diagnostic: String {
    let errors = stderr.tail
    let detail = errors.isEmpty ? stdout.tail : errors
    return detail.isEmpty ? "" : ": \(detail)"
  }
}

extension Engine {
  func withInterruptibleHooks<T>(_ perform: (Engine) throws -> T) throws -> T {
    guard !cli.dryRun,
      project.services.values.contains(where: { service in
        !service["pre_start"].array.isEmpty
          || ServiceHookKind.allCases.contains { !service[$0.rawValue].array.isEmpty }
      })
    else { return try perform(self) }
    return try cli.withInterruptibleCommands { observer in
      try perform(Engine(project: project, options: options, cli: observer, session: session))
    }
  }

  func validateHooks(for service: String, oneOff: Bool = false) throws {
    for kind in ServiceHookKind.allCases where !oneOff || kind == .postStart {
      _ = try hooks(kind, service: service)
    }
  }

  func runHooks(
    _ kind: ServiceHookKind, service: String, container: ContainerRecord,
    forwardOutput: Bool = false,
    check: () throws -> Void = {}
  ) throws {
    guard !cli.dryRun else { return }
    for hook in try hooks(kind, service: service) {
      let output = HookOutput(options: options, forwardOutput: forwardOutput)
      let arguments = hook.environment.invocation(
        for: container, options: hook.options, command: hook.command)
      func checkHook() throws {
        try cli.watchCancellation?.check()
        try cli.checkInterruption()
        try check()
      }
      guard
        let result = try SupervisedCommand.capture(
          cli.process(arguments), discardOutput: true, receive: output.stdout.receive,
          receiveErrors: output.stderr.receive,
          cancellation: cli.watchCancellation,
          check: checkHook)
      else { throw ComposeError("container exec exceeded its supervision timeout") }
      try output.finish(check: checkHook)
      guard result.status == 0 else {
        throw ComposeError(
          "\(hook.path) for container \(container.id) exited with status \(result.status)\(output.diagnostic)",
          code: result.status)
      }
    }
  }

  private func hooks(_ kind: ServiceHookKind, service: String) throws -> [ServiceHook] {
    let entries = project.model["services"][service][kind.rawValue].array
    return try entries.enumerated().map { index, value in
      try ServiceHook(value, path: "services.\(service).\(kind.rawValue)[\(index)]")
    }
  }
}

enum ServiceHookKind: String, CaseIterable {
  case postStart = "post_start"
  case preStop = "pre_stop"
}

private struct ServiceHook {
  let path: String
  let command: [String]
  let options: [String]
  let environment: ExecEnvironment

  init(_ value: Value, path: String) throws {
    self.path = path
    command = value["command"].strings
    guard let executable = command.first, !executable.isEmpty,
      !command.contains(where: { $0.contains("\0") })
    else { throw ComposeError("\(path).command requires a nonempty executable and no NUL bytes") }
    if value["privileged"].bool == true {
      throw ComposeError("\(path).privileged is unsupported by Apple container exec")
    }

    var options: [String] = []
    if let user = value["user"].string, !user.isEmpty {
      guard !user.contains("\0") else { throw ComposeError("\(path).user must not contain NUL") }
      options.append("--user=\(user)")
    }
    if let directory = value["working_dir"].string, !directory.isEmpty {
      guard directory.hasPrefix("/"), !directory.contains("\0") else {
        throw ComposeError("\(path).working_dir must be an absolute container path without NUL")
      }
      options += ["--workdir", directory]
    }
    environment = try ExecEnvironment(value["environment"].object, path: "\(path).environment")
    self.options = options
  }
}
