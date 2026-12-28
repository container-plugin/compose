import ContainerAPIClient
import ContainerResource
import ContainerXPC
import Darwin
import Foundation

struct AttachmentTerminal {
  private struct Size: Equatable {
    let width: UInt16
    let height: UInt16
  }

  private let container: ContainerRecord
  private let start: ObservedStart
  private var previousSize: Size?

  init?(container: ContainerRecord, start: ObservedStart) {
    guard start.terminal, isatty(STDOUT_FILENO) == 1 else { return nil }
    self.container = container
    self.start = start
  }

  mutating func update(in project: Project, cli: AppleCLI) {
    var window = winsize()
    guard ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &window) == 0,
      window.ws_col != 0, window.ws_row != 0
    else { return }
    let size = Size(width: window.ws_col, height: window.ws_row)
    guard size != previousSize else { return }

    if container.oneOff {
      guard let runID = start.runID, runID == container.labels[Label.runID],
        project.isObservingRun(container)
      else { return }
      return resize(to: size, in: project, cli: cli)
    }

    let lock = open(
      project.serviceSettingsFile(container.id).path,
      O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
    )
    guard lock >= 0 else { return }
    defer { close(lock) }
    guard let supervisor = start.supervisor, project.isSupervised(container.id),
      project.supervisorToken(container.id) == supervisor
    else { return }
    resize(to: size, in: project, cli: cli)
  }

  private mutating func resize(to size: Size, in project: Project, cli: AppleCLI) {
    guard ObservedStart.read(container, in: project) == start else { return }
    let redraw = previousSize == nil
    previousSize = size
    do {
      let worker = try Compose.worker([
        "__resize_attachment", container.id, start.instance, String(size.width),
        String(size.height), String(redraw),
      ])
      guard let result = try SupervisedCommand.capture(worker, timeout: 2) else {
        throw ComposeError("resize request timed out")
      }
      guard result.status == 0 else {
        let detail = String(decoding: result.diagnostics, as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        throw ComposeError(detail.isEmpty ? "resize request failed" : detail)
      }
    } catch {
      let message = "could not resize the terminal for \(container.id): \(error)"
      cli.progressWarning(message, resource: .container(container.id), text: message)
    }
  }

  static func resize(_ arguments: [String]) async throws {
    guard arguments.count == 5, let width = UInt16(arguments[2]), let height = UInt16(arguments[3]),
      let redraw = Bool(arguments[4]), width > 0, height > 0
    else { throw ComposeError("invalid attachment dimensions") }

    let id = arguments[0]
    let snapshot = try await ContainerClient().get(id: id)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(ManagedContainer(snapshot))
    let container = try ContainerRecord(Value.parseJSON(String(decoding: data, as: UTF8.self)))
    guard container.id == id, container.running, snapshot.configuration.initProcess.terminal,
      container.startIdentity == arguments[1]
    else { return }

    // Only bootstrap returns the init process handle. Resize the existing process directly.
    let client = XPCClient(service: NetworkClient.defaultServiceIdentifier)
    func sendResize(width: UInt16) async throws {
      let request = XPCMessage(route: .containerResize)
      request.set(key: .id, value: id)
      request.set(key: .processIdentifier, value: id)
      request.set(key: .width, value: UInt64(width))
      request.set(key: .height, value: UInt64(height))
      try await client.send(request)
    }
    if redraw {
      // Linux sends SIGWINCH only when the PTY size changes.
      try? await sendResize(width: width == .max ? width - 1 : width + 1)
    }
    try await sendResize(width: width)
  }
}
