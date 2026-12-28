import ContainerResource
import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct ServiceHooksTests {
  @Test func startAndStopRunHooksInOrderWithNativeArguments() throws {
    let fixture = try ServiceHookFixture(
      hooks: """
        post_start:
          - command: printf 'two words' && echo discarded
            user: guest:1042
            working_dir: /a path
            environment: [EXTRA=hook=value, EMPTY=]
          - command: [printf, '', '--user', 'literal && operator']
        pre_stop:
          - command: [sh, '-c', 'echo pre-stop']
        """)
    defer { fixture.remove() }

    let start = try fixture.invoke(["start", "app"])
    try #require(start.status == 0, Comment(rawValue: start.error))
    let stop = try fixture.invoke(["stop", "app"])
    try #require(stop.status == 0, Comment(rawValue: stop.error))

    #expect(
      try fixture.calls() == [
        ["start", "hooks-app-1"],
        [
          "exec", "--user=guest:1042", "--workdir", "/a path", "--env", "EMPTY=",
          "--env", "EXTRA=hook=value", "hooks-app-1", "printf", "two words",
        ],
        ["exec", "hooks-app-1", "printf", "", "--user", "literal && operator"],
        ["exec", "hooks-app-1", "sh", "-c", "echo pre-stop"],
        ["stop", "--time", "10", "--", "hooks-app-1"],
      ])
  }

  @Test func hooksRemoveInheritedValuesAndPreserveEmptyAssignments() throws {
    let container = try ContainerRecord([
      "id": "hooks-app-1", "status": ["state": "running"],
      "configuration": ["initProcess": ["environment": ["INHERITED=unchanged", "OVERRIDE=old"]]],
    ])
    let environment = try ExecEnvironment(
      ["INHERITED": .null, "OVERRIDE": ""], path: "services.app.post_start[0].environment")
    let invocation = environment.invocation(
      for: container, options: ["--workdir", "/app", "--user=guest:1042"],
      command: ["/app/hook=run", "", "--user"])
    try #require(invocation.first == NativeCommand.exec.rawValue)
    let request = try NativeExec.parse(Array(invocation.dropFirst()))
    let process = try request.configuration(
      inheriting: ProcessConfiguration(
        executable: "/app/service", arguments: ["ignored"],
        environment: ["INHERITED=unchanged", "OVERRIDE=old", "OTHER=kept"], terminal: true))
    #expect(process.environment == ["OTHER=kept", "OVERRIDE="])
    #expect(process.executable == "/app/hook=run")
    #expect(process.arguments == ["", "--user"])
    #expect(process.user.description == "guest:1042")
    #expect(process.workingDirectory == "/app")
    #expect(!process.terminal)
  }

  @Test func hooksKeepIdenticalEnvironmentValuesWithoutAnEnvExecutable() throws {
    let fixture = try ServiceHookFixture(
      hooks: """
        post_start:
          - command: [/app/hook]
            environment: {OVERRIDE: service, INHERITED: unchanged}
        """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["start", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(try fixture.calls().last == ["exec", "hooks-app-1", "/app/hook"])
  }

  @Test func failingPreStopKeepsContainerRunningAndSkipsLaterHooks() throws {
    let fixture = try ServiceHookFixture(
      state: "running",
      hooks: """
        pre_stop:
          - command: [fail-hook]
          - command: [skipped-hook]
        """)
    defer { fixture.remove() }

    let stop = try fixture.invoke(["stop", "app"])
    #expect(stop.status == 42)
    #expect(stop.error.contains("services.app.pre_stop[0]"))
    #expect(try fixture.calls() == [["exec", "hooks-app-1", "fail-hook"]])
  }

  @Test(arguments: [
    ("command: []", "command"),
    ("command: [true-command]\n    privileged: true", "privileged"),
    ("command: [true-command]\n    working_dir: relative", "working_dir"),
    ("command: [true-command]\n    environment: {'BAD=KEY': value}", "environment"),
  ])
  func rejectsUnsupportedHooksBeforeStarting(hook: String, field: String) throws {
    let fixture = try ServiceHookFixture(hooks: "post_start:\n  - \(hook)")
    defer { fixture.remove() }

    let result = try fixture.invoke(["start", "app"])
    #expect(result.status == 1)
    #expect(result.error.contains("services.app.post_start[0].\(field)"))
    #expect(try fixture.calls().isEmpty)
  }

  @Test func dryRunSkipsHookProcesses() throws {
    let fixture = try ServiceHookFixture(hooks: "post_start: [{command: [fail-hook]}]")
    defer { fixture.remove() }

    let result = try fixture.invoke(["--dry-run", "start", "app"])
    #expect(result.status == 0, Comment(rawValue: result.error))
    #expect(try fixture.calls().isEmpty)
  }

  @Test func explicitLifecycleCommandsOnlyReportHookOutputOnFailure() throws {
    let success = try ServiceHookFixture(hooks: "post_start: [{command: [noisy-hook]}]")
    defer { success.remove() }
    let start = try success.invoke(["start", "app"])
    #expect(start.status == 0)
    #expect(!start.error.contains("hook diagnostic"))

    let failure = try ServiceHookFixture(
      hooks: "post_start: [{command: [noisy-hook, fail-hook]}]")
    defer { failure.remove() }
    let failed = try failure.invoke(["start", "app"])
    #expect(failed.status == 42)
    #expect(failed.error.contains("services.app.post_start[0]"))
    #expect(failed.error.contains("hook diagnostic"))
  }

  @Test func jsonDiagnosticsKeepFailedHookOutputOutOfProgress() throws {
    let fixture = try ServiceHookFixture(
      hooks: "post_start: [{command: [noisy-hook, fail-hook]}]")
    defer { fixture.remove() }
    let result = try fixture.invoke(["--progress=json", "start", "app"])
    #expect(result.status == 42)
    let records = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    let diagnostic = try #require(records.last)
    #expect(diagnostic["error"] == true)
    #expect(
      diagnostic["message"]
        == "services.app.post_start[0] for container hooks-app-1 exited with status 42")
    #expect(!result.error.contains("hook diagnostic"))
    #expect(!result.error.contains("noisy-hook"))
  }

  @Test func failedHookPrefersRecentDiagnosticsOverLaterStandardOutput() throws {
    let fixture = try ServiceHookFixture(
      hooks: "post_start: [{command: [diagnostic-tail, fail-hook]}]")
    defer { fixture.remove() }
    let result = try fixture.invoke(["start", "app"])
    #expect(result.status == 42)
    #expect(result.error.contains("recent failure"))
    #expect(!result.error.contains("old failure"))
    #expect(!result.error.contains("outdated progress"))
    #expect(!result.error.contains("stdout noise"))
  }

  @Test func failedHookReportsTheEndOfAnOversizedLine() throws {
    let fixture = try ServiceHookFixture(
      hooks: "post_start: [{command: [long-line, fail-hook]}]")
    defer { fixture.remove() }
    let result = try fixture.invoke(["start", "app"])
    #expect(result.status == 42)
    #expect(result.error.contains("final failure"))
    #expect(!result.error.contains("initial progress"))
    #expect(!result.error.contains("\u{fffd}"))
    #expect(result.error.utf8.count < 2300)
  }
}

private struct ServiceHookFixture {
  let directory: URL
  let binary: URL

  init(state: String = "stopped", hooks: String) throws {
    let files = FileManager.default
    binary = try composeExecutable()
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    let yaml = """
      name: hooks
      services:
        app:
          image: alpine
          environment: {OVERRIDE: service, INHERITED: unchanged}

      """ + hooks.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n") + "\n"
    try yaml.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let stub = directory.appendingPathComponent("container")
    try Self.stub.write(to: stub, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
    try state.write(
      to: directory.appendingPathComponent("state"), atomically: true, encoding: .utf8)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func invoke(_ arguments: [String]) throws -> (status: Int32, error: String) {
    let child = Process()
    child.executableURL = binary
    child.currentDirectoryURL = directory
    child.arguments = ["--file", directory.appendingPathComponent("compose.yaml").path] + arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    let diagnostics = directory.appendingPathComponent("diagnostics")
    try Data().write(to: diagnostics)
    let stderr = try FileHandle(forWritingTo: diagnostics)
    defer { try? stderr.close() }
    child.standardError = stderr
    let finished = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in finished.signal() }
    try child.run()
    guard finished.wait(timeout: .now() + .seconds(10)) == .success else {
      _ = kill(child.processIdentifier, SIGKILL)
      throw ComposeError("compose \(arguments.joined(separator: " ")) timed out")
    }
    return (child.terminationStatus, try String(contentsOf: diagnostics, encoding: .utf8))
  }

  func calls() throws -> [[String]] {
    let path = directory.appendingPathComponent("calls")
    guard FileManager.default.fileExists(atPath: path.path) else { return [] }
    return try Data(contentsOf: path).split(separator: 10).map { call in
      call.split(separator: 0, omittingEmptySubsequences: false).dropLast().map {
        String(decoding: $0, as: UTF8.self)
      }
    }
  }

  private static let stub = #"""
    #!/bin/sh
    set -eu
    if [ "$1" = list ]; then
      printf '[{"id":"hooks-app-1","configuration":{"initProcess":{"environment":["OVERRIDE=service","INHERITED=unchanged"]},"labels":{"com.docker.compose.project":"hooks","com.docker.compose.service":"app","com.docker.compose.config-hash":"fixture"}},"status":{"state":"%s"}}]\n' "$(cat state)"
      exit 0
    fi
    { printf '%s\0' "$@"; printf '\n'; } >> calls
    case "$1" in
      start) printf running > state ;;
      stop) printf stopped > state ;;
      exec)
        [ "$(cat state)" = running ] || exit 96
        for argument do
          case "$argument" in
            noisy-hook) printf 'hook diagnostic\n' >&2 ;;
            long-line)
              /usr/bin/perl -e 'print "initial progress ", "\xe2\x98\x83" x 32768, " final failure"' >&2
              ;;
            diagnostic-tail)
              printf 'old failure\n' >&2
              for i in 1 2 3 4 5 6 7 8 9 10; do printf 'message %s\n' "$i" >&2; done
              printf 'outdated progress\rrecent failure\r\n' >&2
              /usr/bin/perl -e 'print "stdout noise" x 16384'
              ;;
            fail-hook) exit 42 ;;
          esac
        done
        ;;
      *) exit 97 ;;
    esac
    """#
}
