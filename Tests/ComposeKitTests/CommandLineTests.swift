import Foundation
import Testing

@testable import ComposeKit

struct CommandLineTests {
  @Test func bridgeRoutesNestedFlagsWithoutConfusingFileAndFrom() throws {
    let create = try Options.parse([
      "-f", "stack.yaml", "bridge", "transformations", "create", "-f", "example:1", "out",
    ])
    #expect(create.command == "bridge transformations create")
    #expect(create.values("file") == ["stack.yaml"])
    #expect(create.value("from") == "example:1")
    #expect(create.arguments == ["out"])
    let list = try Options.parse(["bridge", "transformations", "ls", "-q"])
    #expect(list.command == "bridge transformations list")
    #expect(list.has("quiet"))
    let convert = try Options.parse(["bridge", "convert", "-t", "first", "-tsecond", "-yo", "out"])
    #expect(convert.values("transformation") == ["first", "second"])
    #expect(convert.has("yes"))
    #expect(convert.value("output") == "out")
    #expect(try Options.parse(["bridge"]).has("help"))
    #expect(try Options.parse(["bridge", "transformations"]).has("help"))
    #expect(throws: ComposeError.self) { try Options.parse(["bridge", "unknown"]) }
    #expect(throws: ComposeError.self) {
      try Options.parse(["bridge", "convert", "--from", "img"])
    }
  }

  @Test(arguments: ["bridge", "bridge transformations"])
  func bridgeGroupHelpValidatesFlagsAfterAnUnknownCommand(group: String) throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    let command = group.split(separator: " ").map(String.init)
    let invalid = try fixture.invoke(command + ["--help", "bogus", "--unknown"])
    #expect(invalid.status == 1 && invalid.output.isEmpty)
    #expect(invalid.error == "unknown flag: --unknown\n")

    let help = try fixture.invoke(command + ["bogus", "--help"])
    #expect(help.status == 0 && help.error.isEmpty)
    #expect(help.output.hasPrefix("Usage:  container compose \(group) [OPTIONS] COMMAND\n"))
    #expect(!fixture.contactedBackend)
  }

  @Test func bridgeDoesNotReplaceAnUnconfirmedOutputDirectory() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    try "services: {web: {image: alpine}}".write(to: input, atomically: true, encoding: .utf8)
    let output = directory.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    let existing = output.appendingPathComponent("saved")
    try Data("previous".utf8).write(to: existing)
    let args = ["-f", input.path, "bridge", "convert", "-o"]
    #expect(await Compose.run(args + [output.path]) != 0)
    #expect(await Compose.run(args + [directory.path, "--yes"]) != 0)
    #expect(await Compose.run(args + [output.path, "--yes", "--dry-run"]) != 0)
    #expect(await Compose.run(["bridge", "transformations", "create", output.path]) != 0)
    #expect(try String(contentsOf: existing, encoding: .utf8) == "previous")
  }

  @Test func routesFlagsByCommandAndRetainsGuestArguments() throws {
    let run = try Options.parse([
      "-pdemo", "-f", "a.yaml", "--file=b.yaml", "run", "-dT", "-p", "80:80", "api", "tool",
      "--help", "-p",
    ])
    #expect(run.value("project-name") == "demo")
    #expect(run.values("file") == ["a.yaml", "b.yaml"])
    #expect(run.value("publish") == "80:80")
    #expect(run.has("detach") && run.has("no-TTY"))
    #expect(!run.has("help"))
    #expect(run.arguments == ["api", "tool", "--help", "-p"])
    let logs = try Options.parse(["logs", "-f", "app", "--tail=4"])
    #expect(logs.has("follow"))
    #expect(logs.value("tail") == "4")
    #expect(logs.arguments == ["app"])
  }

  @Test func rejectsInvalidInput() {
    for args in [
      ["up", "--typo"], ["--file"], ["ps", "-d"], ["exec", "--index", "invalid", "api", "true"],
      ["up", "--wait-timeout=-1"],
      ["bogus"],
    ] {
      #expect(throws: ComposeError.self) { try Options.parse(args) }
    }
  }

  @Test func malformedLongFlagDiagnosticsExcludeAttachedValues() throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    for (argument, spelling) in [
      ("---quiet", "---quiet"),
      ("---quiet=placeholder", "---quiet"),
      ("--=placeholder", "--="),
    ] {
      let result = try fixture.invoke(["config", argument, "--help"])
      #expect(result.status == 1 && result.output.isEmpty)
      #expect(result.error == "bad flag syntax: \(spelling)\n")
    }
    #expect(!fixture.contactedBackend)
  }

  @Test func emptyBuildSSHOptionSuppressesLegacyProgressWarning() throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    try Data("services: {app: {build: {dockerfile_inline: 'FROM scratch'}}}\n".utf8).write(
      to: fixture.directory.appendingPathComponent("compose.yaml"))

    let args = ["build", "--print", "--progress=plain"]
    let legacy = try fixture.invoke(args)
    #expect(legacy.status == 0)
    #expect(legacy.error.contains("--progress is a global flag"))

    let agent = try fixture.invoke(args + ["--ssh="])
    #expect(agent.status == 0 && agent.error.isEmpty)
    #expect(try Value.parseJSON(agent.output)["target"]["app"]["ssh"] == ["default"])
    #expect(!fixture.contactedBackend)
  }

  @Test func routesRootOnlyOptionsAndLegacyChildOptions() throws {
    for args in [
      ["config", "--file=compose.yaml"], ["config", "--progress=json"], ["ps", "--parallel=2"],
      ["pull", "--parallel=2"], ["watch", "--workdir=."],
    ] {
      #expect(throws: ComposeError.self) { try Options.parse(args) }
    }
    let pull = try Options.parse(["--parallel=2", "pull", "--parallel=false", "--no-parallel=t"])
    #expect(pull.parallelLimit == 2)
    #expect(pull.legacyWarnings.count == 2)
    let build = try Options.parse(["build", "--compress=false", "--force-rm", "--progress=quiet"])
    #expect(build.value("progress") == "quiet")
    #expect(build.legacyWarnings.count == 1)
    var run = try Options.parse(["--workdir=project", "run", "--workdir=/guest", "web"])
    try run.applyLegacyProjectOptions()
    #expect(run.value("project-directory") == "project")
    #expect(run.value("workdir") == "/guest")
    #expect(try Options.parse(["config", "--dry-run", "--help=false"]).has("dry-run"))
  }

  @Test func parsesDockerTimeoutValues() throws {
    #expect(try Options.parse(["stop", "-t", "-1"]).seconds("timeout") == -1)
    #expect(try Options.parse(["up", "--timeout=0"]).seconds("timeout") == 0)
    #expect(try Options.parse(["start", "--wait-timeout=-2"]).seconds("wait-timeout") == -2)
    #expect(
      try Options.parse(["up", "--wait-timeout=2147483648"]).seconds("wait-timeout")
        == 2_147_483_648)
    #expect(throws: ComposeError.self) { try Options.parse(["up", "--wait-timeout=-2"]) }
  }

  @Test func runNormalizesLegacyOptionsAndStopsScanningAtTheService() throws {
    let options = try Options.parse([
      "run", "-it", "--labels=a=b,c=d", "--label", "other=value", "--volumes", "data:/app", "--",
      "web", "printf", "--", "-T", "--help",
    ])
    #expect(options.has("interactive") && options.has("tty"))
    #expect(options.values("label") == ["a=b,c=d", "other=value"])
    #expect(options.values("volume") == ["data:/app"])
    #expect(options.arguments == ["web", "printf", "--", "-T", "--help"])
    #expect(try Options.parse(["up", "--y=t"]).has("yes"))
    #expect(try Options.parse(["create", "--y=F"]).has("yes=false"))
  }

  @Test func runRequiresAssignmentsForEveryCommandLineLabel() throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    try Data(
      """
      services: {app: {image: alpine}}
      jobs: {manual: {image: alpine, command: ["true"], triggers: {manual: true}}}
      """.utf8
    ).write(to: fixture.directory.appendingPathComponent("compose.yaml"))
    for target in ["app", "manual"] {
      for option in ["--label", "--labels", "-l"] {
        let result = try fixture.invoke(["run", "--label", "valid=", option, "bare", target])
        #expect(result.status == 1 && result.output.isEmpty)
        #expect(
          result.error.contains("label must be set as KEY=VALUE"), Comment(rawValue: result.error))
      }
    }
    #expect(!fixture.contactedBackend)
  }

  @Test func scaleRejectsInvalidSpecifiersBeforeResolvingProjectOrService() throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    for (flags, specifiers, message) in [
      (["-f", "missing.yaml"], ["app=-1"], "replica count must be a non-negative integer"),
      ([], ["missing=-1"], "replica count must be a non-negative integer"),
      ([], ["=1"], "invalid scale specifier: =1"),
      ([], ["app="], "invalid scale specifier: app="),
      ([], ["app=0x1"], "replica count must be an integer"),
      ([], ["app=-1", "app=0"], "replica count must be a non-negative integer"),
    ] {
      let result = try fixture.invoke(flags + ["scale"] + specifiers)
      #expect(result.status == 1 && result.output.isEmpty)
      #expect(result.error.contains(message))
    }
    #expect(!fixture.contactedBackend)
  }

  @Test(arguments: ["up", "create"])
  func lifecycleRejectsInvalidOverridesBeforeContactingBackend(command: String) throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    for (flags, message) in [
      (["--scale", "app=-1"], "replica count must be a non-negative integer"),
      (["--scale", "=1"], "expected SERVICE=REPLICAS"),
      (["--pull="], "invalid pull policy"),
      (["--pull=invalid"], "invalid pull policy"),
      (["--pull=build", "--scale", "app=-1"], "replica count must be a non-negative integer"),
      (
        ["--pull=if_not_present", "--scale", "app=-1"],
        "replica count must be a non-negative integer"
      ),
      (["--build", "--no-build"], "--build and --no-build are incompatible"),
      (
        ["--force-recreate", "--no-recreate"], "--force-recreate and --no-recreate are incompatible"
      ),
    ] {
      let result = try fixture.invoke([command] + flags)
      #expect(result.status == 1 && result.output.isEmpty)
      #expect(result.error.contains(message))
    }
    #expect(!fixture.contactedBackend)
  }

  @Test func deprecatedLongAliasesStillReachTheirCommands() throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    for command in ["up", "create"] {
      for spelling in ["--y", "--y=false"] {
        let result = try fixture.invoke([command, spelling, "--build", "--no-build"])
        #expect(result.status == 1 && result.output.isEmpty)
        #expect(result.error.contains("--y is deprecated. Use --yes."))
        #expect(result.error.contains("--build and --no-build are incompatible"))
      }
    }
    let down = try fixture.invoke(["down", "--volume=false", "--rmi=invalid"])
    #expect(down.status == 1 && down.output.isEmpty)
    #expect(down.error.contains("--volume is deprecated. Use --volumes."))
    #expect(down.error.contains("--rmi"))
    #expect(!fixture.contactedBackend)
  }

  @Test func explicitRootANSIAndParallelOverrideSubcommandEnvironment() throws {
    let fixture = try CommandLineFixture()
    defer { fixture.remove() }
    let environment = [
      "COMPOSE_ANSI": "always", "COMPOSE_PROGRESS": "plain", "COMPOSE_PARALLEL_LIMIT": "invalid",
    ]
    let inherited = try fixture.invoke(["config", "-q"], environment: environment)
    #expect(inherited.status == 1 && inherited.error.contains("ANSI support is forced"))
    let invalidLimit = try fixture.invoke(
      ["--ansi=never", "config", "-q"], environment: environment)
    #expect(invalidLimit.status == 1 && invalidLimit.error.contains("COMPOSE_PARALLEL_LIMIT"))
    for ansi in ["auto", "never"] {
      let result = try fixture.invoke(
        ["--ansi=\(ansi)", "--parallel=2", "config", "-q"], environment: environment)
      #expect(result.status == 0 && result.output.isEmpty && result.error.isEmpty)
    }
    #expect(!fixture.contactedBackend)
  }
}

private struct CommandLineFixture {
  let binary: URL
  let directory: URL

  init() throws {
    binary = try composeExecutable()
    directory = try envFixtureDirectory()
    let backend = directory.appendingPathComponent("container")
    do {
      try Data("services: {app: {image: alpine}}\n".utf8).write(
        to: directory.appendingPathComponent("compose.yaml"))
      try Data("#!/bin/sh\n: > backend-contacted\nexit 71\n".utf8).write(to: backend)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backend.path)
    } catch {
      remove()
      throw error
    }
  }

  var contactedBackend: Bool {
    FileManager.default.fileExists(
      atPath: directory.appendingPathComponent("backend-contacted").path)
  }

  func remove() {
    try? FileManager.default.removeItem(at: directory)
  }

  func invoke(_ arguments: [String], environment: [String: String] = [:]) throws
    -> (status: Int32, output: String, error: String)
  {
    let child = Process()
    child.executableURL = binary
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "PATH": "\(directory.path):/usr/bin:/bin",
      "HOME": directory.path,
      "CFFIXED_USER_HOME": directory.path,
    ].merging(environment) { _, supplied in supplied }
    child.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    let stderr = Pipe()
    child.standardOutput = stdout
    child.standardError = stderr
    try child.run()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    let error = stderr.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (
      child.terminationStatus, String(decoding: output, as: UTF8.self),
      String(decoding: error, as: UTF8.self)
    )
  }
}
