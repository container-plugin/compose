import Darwin
import Foundation
import Synchronization

extension Engine {
  func commitImage() throws {
    let arguments = options.arguments
    guard let service = arguments.first, !service.isEmpty, arguments.count <= 2,
      arguments.count == 1 || !arguments[1].isEmpty
    else {
      throw ComposeError("usage: compose commit [OPTIONS] SERVICE [REPOSITORY[:TAG]]")
    }
    try session.acquire(project.name, dryRun: cli.dryRun)
    defer { session.release() }
    let container = try operationContainer(service, running: false)
    cli.resourceProgress(container.id, status: .working, text: "Committing")
    if cli.dryRun {
      cli.resourceProgress(container.id, status: .done, text: "Committed")
      return
    }
    let pauseForCommit =
      operationFlag("pause", default: true) && container.running && !container.paused
    let image =
      arguments.dropFirst().first ?? "container-compose/commit:\(UUID().uuidString.lowercased())"
    let metadata = try CommitMetadata(
      options: options, container: container, service: project.serviceSettings(for: container),
      image: image, cli: cli)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let rootfs = directory.appendingPathComponent("rootfs.tar")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let child = try cli.process(["export", "--output", rootfs.path, "--", container.id])
    let diagnostics = Pipe()
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = diagnostics

    let interrupted = Mutex<Int32?>(nil)
    let numbers: [Int32] = [SIGINT, SIGTERM]
    let sources = numbers.map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      let ready = DispatchSemaphore(value: 0)
      source.setRegistrationHandler { ready.signal() }
      source.setEventHandler {
        interrupted.withLock { received in
          guard received == nil else { return }
          received = number
          if child.isRunning { kill(child.processIdentifier, number) }
        }
      }
      source.activate()
      ready.wait()
      // The caught signal returns to its default action when the child execs.
      signal(number, { _ in })
      return source
    }
    defer {
      for source in sources { source.cancel() }
      for number in numbers { signal(number, SIG_DFL) }
    }

    if let number = interrupted.withLock({ $0 }) {
      throw ComposeError("", code: 128 + number)
    }
    let controls = Engine(
      project: project, options: options, cli: AppleCLI(progress: .quiet), session: session)
    if pauseForCommit { try controls.changePause([container], pause: true) }
    let snapshot = Result {
      guard let current = try currentContainer(container), current.state == container.state,
        current.raw["status"]["startedDate"] == container.raw["status"]["startedDate"]
      else { throw ComposeError("container \(container.id) changed before commit") }
      try interrupted.withLock { received in
        if let received { throw ComposeError("", code: 128 + received) }
        try child.run()
      }
      let data = diagnostics.fileHandleForReading.readDataToEndOfFile()
      child.waitUntilExit()
      let code = cli.terminationCode(child)
      if code != 0 {
        let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(
          in: .whitespacesAndNewlines)
        throw ComposeError(
          detail.isEmpty ? "container export exited with status \(code)" : detail, code: code)
      }
    }
    var resumeFailure: (any Error)?
    if pauseForCommit {
      do { try controls.resume(container) } catch {
        let message = "could not resume \(container.id). Retry with 'compose unpause \(service)'"
        cli.progressWarning(message, resource: .named(container.id), text: message)
        resumeFailure = error
      }
    }
    if let number = interrupted.withLock({ $0 }) {
      throw ComposeError("", code: 128 + number)
    }
    try snapshot.get()
    let archive = try metadata.archive(rootfs: rootfs)
    if let number = interrupted.withLock({ $0 }) {
      throw ComposeError("", code: 128 + number)
    }
    let loaded = try cli.capture(["image", "load", "--input", archive.file.path])
    if arguments.count == 1 { print(loaded, terminator: "") }
    cli.resourceProgress(container.id, status: .done, text: "Committed as \(archive.digest)")
    if let resumeFailure { throw resumeFailure }
  }
}
