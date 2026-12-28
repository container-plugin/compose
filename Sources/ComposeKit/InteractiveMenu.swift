import Darwin
import Foundation
import Synchronization

extension Engine {
  var canOpenMenu: Bool {
    guard !cli.dryRun, !options.has("detach"), !options.has("no-start"), !options.has("wait"),
      !options.has("menu=false"), isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
      cli.progressMode.rendersTTY(ansi: options.value("ansi"))
    else { return false }
    return InteractiveMenu.hasForeground
  }
}

final class InteractiveMenu: Sendable {
  enum Action: Character {
    case detach = "d"
    case watch = "w"
    case logs = "l"
    case stop = "q"
    case help = "h"
    case question = "?"
    case newline = "\n"
    case enter = "\r"
  }

  private enum Input {
    case idle
    case open(termios)
    case suspended
    case closed

    var active: Bool {
      switch self {
      case .open, .suspended: true
      case .idle, .closed: false
      }
    }
  }

  private let input = Mutex(Input.idle)
  private let finished = DispatchGroup()

  static var hasForeground: Bool {
    let foreground = tcgetpgrp(STDIN_FILENO)
    return foreground < 0 || foreground == getpgrp()
  }

  func open(onKey: @escaping @Sendable (Action) -> Void) -> Bool {
    input.withLock {
      guard case .idle = $0, Self.hasForeground, let saved = Self.acquireTerminal() else {
        return false
      }
      $0 = .open(saved)
      finished.enter()
      Thread.detachNewThread {
        self.readActions(onKey)
      }
      return true
    }
  }

  private static func acquireTerminal() -> termios? {
    var terminal = termios()
    guard tcgetattr(STDIN_FILENO, &terminal) == 0 else { return nil }
    let saved = terminal
    terminal.c_lflag &= ~tcflag_t(ICANON | ECHO)
    let disabled = cc_t(exactly: fpathconf(STDIN_FILENO, _PC_VDISABLE))
    withUnsafeMutableBytes(of: &terminal.c_cc) {
      if let disabled { $0[Int(VQUIT)] = disabled }
      // A signal can flush input between poll and read.
      $0[Int(VMIN)] = 0
      $0[Int(VTIME)] = 0
    }
    guard tcsetattr(STDIN_FILENO, TCSANOW, &terminal) == 0 else { return nil }
    return saved
  }

  private func readActions(_ onKey: (Action) -> Void) {
    defer {
      close()
      finished.leave()
    }
    var stdin = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let idle = DispatchSemaphore(value: 0)
    while true {
      let canRead = input.withLock { input -> Bool? in
        guard input.active else { return nil }
        guard Self.hasForeground else { return false }
        if case .suspended = input {
          guard let saved = Self.acquireTerminal() else { return nil }
          input = .open(saved)
        }
        return true
      }
      guard let canRead else { return }
      // A background continuation can regain the terminal without another SIGCONT.
      if !canRead {
        _ = idle.wait(timeout: .now() + .milliseconds(100))
        continue
      }
      let ready = poll(&stdin, 1, 100)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      guard ready > 0, stdin.revents & Int16(POLLIN) != 0 else { return }
      var key: UInt8 = 0
      guard
        let count = input.withLock({ input -> Int? in
          guard case .open = input, Self.hasForeground else { return nil }
          return read(STDIN_FILENO, &key, 1)
        })
      else { continue }
      if count == 0 && stdin.revents & Int16(POLLHUP) == 0 { continue }
      guard count == 1 else { return }
      if let action = Action(rawValue: Character(Unicode.Scalar(key))) { onKey(action) }
    }
  }

  func suspend() {
    input.withLock {
      if case .open(var saved) = $0 {
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved)
        $0 = .suspended
      }
      // The lock keeps the reader from reacquiring the terminal until the process continues.
      _ = kill(getpid(), SIGSTOP)
    }
  }

  func close() {
    input.withLock {
      if case .open(var terminal) = $0 {
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &terminal)
      }
      $0 = .closed
    }
  }

  func waitForReader() {
    finished.wait()
  }
}

final class MenuWatch: Sendable {
  private struct Run: Sendable {
    let cancellation = WatchCancellation()
    let finished = DispatchGroup()
  }

  private struct State: Sendable {
    var run: Run?
    var closed = false
  }

  private let state = Mutex(State())
  private let applying = Mutex(false)
  private let engine: Engine
  private let services: [String]

  init(engine: Engine, services: [String]) {
    self.engine = engine
    self.services = services
  }

  var isApplyingChanges: Bool { applying.withLock { $0 } }

  func start(
    _ prepared: WatchPlan,
    onFailure: @escaping @Sendable (any Error) -> Void = { warn($0.localizedDescription) }
  ) {
    state.withLock { state in
      guard state.run == nil, !state.closed else { return }
      let run = Run()
      state.run = run
      run.finished.enter()
      Thread.detachNewThread {
        defer { run.finished.leave() }
        do {
          try self.engine.watchChanges(
            prepared, cancellation: run.cancellation,
            applyingChanges: { changing in self.applying.withLock { $0 = changing } })
        } catch is CancellationError {
        } catch {
          onFailure(error)
        }
      }
    }
  }

  func toggle() throws {
    if stop() {
      warn("Watch disabled")
    } else {
      start(try engine.watchPlan(services))
    }
  }

  @discardableResult
  func stop() -> Bool {
    guard
      let (run, wasRunning) = state.withLock({ state -> (Run, Bool)? in
        guard let run = state.run else { return nil }
        let wasRunning = run.finished.wait(timeout: .now()) == .timedOut
        run.cancellation.cancel()
        return (run, wasRunning)
      })
    else { return false }
    run.finished.wait()
    state.withLock {
      if $0.run?.cancellation === run.cancellation { $0.run = nil }
    }
    return wasRunning
  }

  func cancel() {
    state.withLock {
      $0.closed = true
      $0.run?.cancellation.cancel()
    }
  }

  func close() {
    cancel()
    stop()
  }
}
