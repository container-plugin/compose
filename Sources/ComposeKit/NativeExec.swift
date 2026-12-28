import ArgumentParser
import ContainerAPIClient
import ContainerResource
import Foundation
import Logging

struct NativeExec: ParsableArguments {
  @OptionGroup var process: Flags.Process
  @Option var unsetEnv: [String] = []
  @Flag var detach = false
  @Argument var id: String
  @Argument(parsing: .captureForPassthrough) var command: [String]

  func configuration(inheriting initial: ProcessConfiguration) throws -> ProcessConfiguration {
    guard let executable = command.first, !executable.isEmpty else {
      throw ComposeError("exec requires a command")
    }
    var config = initial
    config.executable = executable
    config.arguments = Array(command.dropFirst())
    config.terminal = process.tty
    config.workingDirectory = process.cwd ?? initial.workingDirectory
    if let user = process.user { config.user = .raw(userString: user) }
    let replaced = Set(unsetEnv + process.env.map { String($0.prefix { $0 != "=" }) })
    config.environment.removeAll { replaced.contains(String($0.prefix { $0 != "=" })) }
    config.environment += process.env
    return config
  }

  func perform() async throws -> Int32 {
    let client = ContainerClient()
    let container = try await client.get(id: id)
    guard container.status == .running else {
      throw ComposeError("container \(id) is not running")
    }
    let config = try configuration(inheriting: container.configuration.initProcess)
    let io = try ProcessIO.create(
      tty: process.tty, interactive: process.interactive, detach: detach)
    defer { try? io.close() }
    let task = try await client.createProcess(
      containerId: id, processId: UUID().uuidString.lowercased(),
      configuration: config, stdio: io.stdio)
    if detach {
      try await task.start()
      try io.closeAfterStart()
      return 0
    }
    return try await io.handleProcess(process: task, log: Logger(label: "container-compose"))
  }
}
