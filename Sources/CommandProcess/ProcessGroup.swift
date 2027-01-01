import Darwin
import Foundation

package final class ProcessGroup {
  package struct Exit {
    package let status: Int32
    package let reason: Process.TerminationReason

    package var code: Int32 { reason == .exit ? status : 128 + status }
  }

  package let pid: pid_t
  private var reaped = false

  package init(
    _ command: Process, input: FileHandle? = nil, output: FileHandle? = nil,
    errors: FileHandle? = nil
  ) throws {
    guard let executable = command.executableURL?.path else {
      throw POSIXError(.ENOENT)
    }
    func require(_ code: Int32) throws {
      if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }
    var attributes: posix_spawnattr_t?
    try require(posix_spawnattr_init(&attributes))
    defer { posix_spawnattr_destroy(&attributes) }
    try require(posix_spawnattr_setpgroup(&attributes, 0))
    var mask = sigset_t()
    sigemptyset(&mask)
    try require(posix_spawnattr_setsigmask(&attributes, &mask))
    sigaddset(&mask, SIGINT)
    sigaddset(&mask, SIGTERM)
    try require(posix_spawnattr_setsigdefault(&attributes, &mask))
    try require(
      posix_spawnattr_setflags(
        &attributes,
        Int16(
          POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
            | POSIX_SPAWN_SETSIGDEF)))
    var actions: posix_spawn_file_actions_t?
    try require(posix_spawn_file_actions_init(&actions))
    defer { posix_spawn_file_actions_destroy(&actions) }
    if let directory = command.currentDirectoryURL {
      if #available(macOS 26, *) {
        try require(posix_spawn_file_actions_addchdir(&actions, directory.path))
      } else {
        try require(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
      }
    }
    if let input, input !== FileHandle.nullDevice {
      try require(posix_spawn_file_actions_adddup2(&actions, input.fileDescriptor, STDIN_FILENO))
    } else {
      try require(
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
    }
    func redirect(_ handle: FileHandle?, to descriptor: Int32) throws {
      if handle === FileHandle.nullDevice {
        try require(
          posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_WRONLY, 0))
      } else if let handle {
        try require(posix_spawn_file_actions_adddup2(&actions, handle.fileDescriptor, descriptor))
      } else {
        try require(posix_spawn_file_actions_addinherit_np(&actions, descriptor))
      }
    }
    try redirect(output, to: STDOUT_FILENO)
    try redirect(errors, to: STDERR_FILENO)
    var argv = ([executable] + (command.arguments ?? [])).map { strdup($0) }
    defer { for item in argv { free(item) } }
    guard argv.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
    argv.append(nil)
    var pid: pid_t = 0
    if let environment = command.environment {
      var env = environment.map { strdup("\($0.key)=\($0.value)") }
      defer { for item in env { free(item) } }
      guard env.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
      env.append(nil)
      try require(posix_spawn(&pid, executable, &actions, &attributes, &argv, &env))
    } else {
      try require(posix_spawn(&pid, executable, &actions, &attributes, &argv, environ))
    }
    self.pid = pid
  }

  deinit { stop() }

  package func pollExit() throws -> Exit? {
    var info = siginfo_t()
    while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == -1 {
      if errno == EINTR { continue }
      if errno == ECHILD { reaped = true }
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    guard info.si_pid == pid else { return nil }
    stop()
    return Exit(
      status: info.si_status, reason: info.si_code == CLD_EXITED ? .exit : .uncaughtSignal)
  }

  package func interrupt(_ signal: Int32, grace: Duration) {
    guard !reaped else { return }
    kill(pid, signal)
    let deadline = ContinuousClock.now + grace
    let poll = DispatchSemaphore(value: 0)
    while .now < deadline {
      do {
        if try pollExit() != nil { return }
      } catch {
        break
      }
      _ = poll.wait(timeout: .now() + .milliseconds(40))
    }
    stop()
  }

  package func stop() {
    guard !reaped else { return }
    // WNOWAIT reserves the group leader's PID until all remaining helpers have been signaled.
    kill(-pid, SIGKILL)
    while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
    reaped = true
  }
}
