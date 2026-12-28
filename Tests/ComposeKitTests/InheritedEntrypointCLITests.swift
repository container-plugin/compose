import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct InheritedEntrypointCLITests {
  @Test func clearsImageCommandAndKeepsAllInheritedEntrypointArguments() throws {
    let result = try invoke(entrypoint: ["/opt/cli path", "-fixed", "two words", ""])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.arguments.contains("--entrypoint=/opt/cli path"))
    #expect(result.arguments.suffix(4) == ["demo:local", "-fixed", "two words", ""])
    #expect(!result.arguments.contains("discard-me"))
  }

  @Test func rejectsAnEmptyCommandWhenTheImageHasNoEntrypoint() throws {
    let result = try invoke(entrypoint: [])
    #expect(result.status == 1)
    #expect(result.error.contains("image has no valid inherited entrypoint"))
    #expect(result.arguments.isEmpty)
  }

  @Test func emptyCLIEntrypointRunsTheImageCommandWithoutTheServiceCommand() throws {
    let result = try invoke(
      entrypoint: ["/image-entrypoint"],
      imageCommand: ["/bin/echo", "image command", ""],
      flags: ["--entrypoint", ""], service: "command: [/service-command]")
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.arguments.contains("--entrypoint=/bin/echo"))
    #expect(result.arguments.suffix(3) == ["demo:local", "image command", ""])
    #expect(!result.arguments.contains("/image-entrypoint"))
    #expect(!result.arguments.contains("/service-command"))
  }

  @Test func emptyCLIEntrypointUsesExplicitArgumentsVerbatim() throws {
    let result = try invoke(
      entrypoint: ["/image-entrypoint"], flags: ["--entrypoint", ""],
      command: ["/bin/echo", "-n", "two words", ""])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.arguments.suffix(4) == ["demo:local", "-n", "two words", ""])
    #expect(!result.arguments.contains("/image-entrypoint"))
  }

  @Test(
    arguments: [
      "entrypoint: []", "entrypoint: ''\ncommand: null",
      "entrypoint: []\ncommand: []", "entrypoint: ''\ncommand: ''",
      "entrypoint: ['']", "entrypoint: []\ncommand: ['']",
    ], [false, true])
  func emptyServiceEntrypointRequiresAnExecutable(service: String, create: Bool) throws {
    let result = try invoke(entrypoint: ["/image-entrypoint"], service: service, create: create)
    #expect(result.status == 1)
    #expect(result.error.contains("no executable specified for an empty entrypoint"))
    #expect(result.error.contains("Set command to an executable."))
    #expect(result.arguments.isEmpty)
  }

  @Test(arguments: [false, true])
  func emptyServiceEntrypointRunsAReplacementCommand(create: Bool) throws {
    let result = try invoke(
      entrypoint: ["/image-entrypoint"],
      command: create ? [] : ["/cli-command", "two words", ""],
      service: "entrypoint: []\ncommand: [/service-command, 'two words', '']",
      create: create)
    try #require(result.status == (create ? 88 : 0), Comment(rawValue: result.error))
    #expect(result.arguments.first == (create ? "create" : "run"))
    let entrypoint = try #require(result.arguments.firstIndex(of: "--entrypoint"))
    #expect(
      result.arguments.dropFirst(entrypoint + 1).first
        == (create ? "/service-command" : "/cli-command"))
    #expect(result.arguments.suffix(3) == ["demo:local", "two words", ""])
    #expect(!result.arguments.contains("/image-entrypoint"))
    #expect(!result.arguments.contains("discard-me"))
  }

  @Test func quotedEmptyCLIEntrypointRequiresAnExecutable() throws {
    let result = try invoke(
      entrypoint: ["/image-entrypoint"], flags: ["--entrypoint", "''"],
      service: "command: [/service-command]")
    #expect(result.status == 1)
    #expect(result.error.contains("no executable specified for an empty entrypoint"))
    #expect(result.error.contains("Pass an executable after the service name."))
    #expect(result.arguments.isEmpty)
  }

  @Test func runReadsEnvFilesFromTheInvokingDirectory() throws {
    let result = try invoke(
      entrypoint: ["/image-entrypoint"], flags: ["--env-from-file", "run.env"],
      service: "command: [/bin/true]")
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.arguments.contains("FIXTURE=caller"))
    #expect(!result.arguments.contains("FIXTURE=project"))
  }

  @Test func oneOffRunDoesNotValidateAnUnusedPreStopHook() throws {
    let result = try invoke(
      entrypoint: ["/image-entrypoint"],
      service: "pre_stop: [{command: [quiesce], privileged: true}]")
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.arguments.first == "run")
  }

  @Test func runDoesNotAllocateTTYWhenOnlyInputIsATerminal() throws {
    let result = try invoke(entrypoint: [], command: ["cat"], terminalInput: true)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.arguments.contains("--interactive"))
    #expect(!result.arguments.contains("--tty"))
  }

  @Test(arguments: [false, true])
  func runUsesDotenvPlatformForTheGuestAndInheritedEntrypoint(_ inherited: Bool) throws {
    let result = try invoke(
      entrypoint: ["/arm64"], command: inherited ? [] : ["uname", "-m"],
      alternateEntrypoint: ["/amd64"],
      dotenv: "CONTAINER_DEFAULT_PLATFORM=linux/amd64\n")
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.platform == "linux/amd64")
    #expect(result.arguments.contains("--entrypoint=/amd64") == inherited)
  }

  @Test(
    arguments: [
      (["CONTAINER_DEFAULT_PLATFORM": "linux/arm64"], nil),
      (["DOCKER_DEFAULT_PLATFORM": "linux/arm64"], nil),
      (["DOCKER_DEFAULT_PLATFORM": "linux/amd64"], "linux/arm64"),
    ] as [([String: String], String?)])
  func runPreservesPlatformPrecedence(environment: [String: String], platform: String?) throws {
    let result = try invoke(
      entrypoint: ["/arm64"], alternateEntrypoint: ["/amd64"], platform: platform,
      dotenv: "CONTAINER_DEFAULT_PLATFORM=linux/amd64\n", environment: environment)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.platform == "linux/arm64")
    #expect(result.arguments.contains("--entrypoint=/arm64"))
  }

  private func invoke(
    entrypoint: [String], imageCommand: [String] = ["discard-me"], flags: [String] = [],
    command: [String] = [], service: String = "command: []", terminalInput: Bool = false,
    alternateEntrypoint: [String]? = nil, platform: String? = nil, dotenv: String = "",
    environment: [String: String] = [:], create: Bool = false
  ) throws -> (
    status: Int32, error: String, arguments: [String], platform: String
  ) {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let project = root.appendingPathComponent("project", isDirectory: true)
    try files.createDirectory(at: project, withIntermediateDirectories: true)
    let config = project.appendingPathComponent("compose.yaml")
    try dotenv.write(
      to: project.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try "FIXTURE=caller\n".write(
      to: root.appendingPathComponent("run.env"), atomically: true, encoding: .utf8)
    try "FIXTURE=project\n".write(
      to: project.appendingPathComponent("run.env"), atomically: true, encoding: .utf8)
    try """
    name: commandtest
    services:
      app:
        image: demo:local
        \(service.replacingOccurrences(of: "\n", with: "\n    "))
        \(platform.map { "platform: \($0)" } ?? "")
        network_mode: none
        pull_policy: never
    """.write(to: config, atomically: true, encoding: .utf8)
    func variant(_ architecture: String, _ entrypoint: [String]) -> Value {
      [
        "platform": ["os": "linux", "architecture": .string(architecture)],
        "config": [
          "config": [
            "Entrypoint": .array(entrypoint.map(Value.string)),
            "Cmd": .array(imageCommand.map(Value.string)),
          ]
        ],
      ]
    }
    var variants = [variant("arm64", entrypoint)]
    if let alternateEntrypoint {
      variants.append(variant("amd64", alternateEntrypoint))
    }
    let image: Value = [
      [
        "configuration": ["descriptor": ["digest": "sha256:test"]],
        "variants": .array(variants),
      ]
    ]
    try image.json().write(
      to: root.appendingPathComponent("image"), atomically: true, encoding: .utf8)
    let stub = root.appendingPathComponent("container")
    try #"""
    #!/bin/sh
    set -eu
    case "$1" in
      list) printf '[]\n' ;;
      image) [ "$2" = inspect ]; cat image ;;
      create)
        printf '%s\0' "$@" > arguments
        exit 88
        ;;
      run)
        printf '%s\0' "$@" > arguments
        platform=${CONTAINER_DEFAULT_PLATFORM:-linux/arm64}
        while [ "$#" -gt 1 ]; do
          if [ "$1" = --platform ]; then
            platform=$2
            break
          fi
          shift
        done
        printf '%s' "$platform" > platform
        ;;
      *) exit 90 ;;
    esac
    """#.write(to: stub, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
    let child = Process()
    child.executableURL = try composeExecutable()
    child.currentDirectoryURL = root
    var run = ["-f", config.path, "run", "--rm", "--no-deps"]
    if !terminalInput { run.append("-T") }
    child.arguments = create ? ["-f", config.path, "create"] : run + flags + ["app"] + command
    child.environment = [
      "HOME": root.path, "CFFIXED_USER_HOME": root.path, "PATH": "\(root.path):/usr/bin:/bin",
    ].merging(environment) { _, value in value }
    var master: Int32 = -1
    var slave: Int32 = -1
    if terminalInput {
      try #require(openpty(&master, &slave, nil, nil, nil) == 0)
      child.standardInput = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    } else {
      child.standardInput = FileHandle.nullDevice
    }
    defer { if master >= 0 { close(master) } }
    child.standardOutput = FileHandle.nullDevice
    let stderr = Pipe()
    child.standardError = stderr
    try child.run()
    let diagnostics = stderr.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    let recorded = (try? Data(contentsOf: root.appendingPathComponent("arguments"))) ?? Data()
    let arguments = recorded.split(separator: 0, omittingEmptySubsequences: false).dropLast().map {
      String(decoding: $0, as: UTF8.self)
    }
    let selected =
      (try? String(contentsOf: root.appendingPathComponent("platform"), encoding: .utf8))
      ?? ""
    return (
      child.terminationStatus, String(decoding: diagnostics, as: UTF8.self), arguments, selected
    )
  }
}
