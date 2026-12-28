import Darwin
import Foundation
import Testing

struct ProgressCLITests {
  @Test(arguments: ["json", "quiet", "plain"])
  func configReportsWarningsIndependentlyOfModelOutput(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yml", "services: {}")
    try fixture.write(
      "compose.yaml",
      #"""
      name: progress
      services:
        web:
          image: alpine:3
          network_mode: none
          restart: always
          deploy: {restart_policy: {condition: on-failure}}
          environment: {TOKEN: "${ROUND9_MISSING}"}
      """#)
    let config = try fixture.invoke(["--progress", mode, "config", "--format=json"])
    #expect(config.status == 0)
    let model = try #require(
      JSONSerialization.jsonObject(with: Data(config.output.utf8)) as? [String: Any])
    let services = try #require(model["services"] as? [String: [String: Any]])
    let environment = try #require(services["web"]?["environment"] as? [String: String])
    #expect(environment["TOKEN"] == "")
    for warning in ["Multiple Compose files", "ROUND9_MISSING", "takes precedence over restart"] {
      #expect(config.error.contains(warning))
    }
    if mode == "json" {
      let events = try ProgressRow.decode(config.error)
      #expect(events.count == 3 && events.allSatisfy { $0.status == "Warning" })
      #expect(!config.error.contains(fixture.directory.path))
    }
  }

  @Test func invalidVariablesFormatDoesNotEchoTheValue() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let failure = try fixture.invoke(
      ["--progress=json", "config", "--variables", "--format=round9-private-format"])
    #expect(failure.status == 1 && failure.output.isEmpty)
    let diagnostic = try JSONDecoder().decode(
      ProgressDiagnosticRow.self, from: Data(failure.error.utf8))
    #expect(diagnostic.error)
    #expect(
      diagnostic.message == "config --variables --format expects yaml, json, table, or pretty")
  }

  @Test(arguments: ["json", "quiet", "plain", "tty"])
  func nativeBuildRedactsArgumentsOnSuccessAndFailure(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        web:
          build: {dockerfile_inline: 'FROM scratch'}
      """)
    let arguments = [
      "--progress", mode, "build", "--build-arg", "TOKEN=round9-private-build-value",
    ]
    try fixture.write("echo-build-argument", "")
    let success = try fixture.invoke(arguments)
    #expect(success.status == 0 && success.output.isEmpty)
    #expect(!success.error.contains("round9-private-build-value"))
    if mode == "plain" || mode == "tty" {
      #expect(success.error.contains("build progress for TOKEN=[redacted]"))
    }

    try fixture.write("fail-build-with-argument", "")
    let result = try fixture.invoke(arguments)
    #expect(result.status == 27 && result.output.isEmpty)
    #expect(!result.error.contains("round9-private-build-value"))
    if mode == "json" {
      #expect(try ProgressRow.decode(result.error).map(\.status) == ["Working", "Error"])
    } else {
      #expect(result.error.contains("build failed for TOKEN=[redacted]"))
    }
  }

  @Test(arguments: ["json", "quiet"])
  func providerProgressAndFailuresKeepOptionValuesPrivate(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let provider = fixture.directory.appendingPathComponent("round9-provider").path
    let environment = ["COMPOSE_PROVIDER_EXECUTABLES": "{\"round9-fixture\":\"\(provider)\"}"]
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        db:
          image: alpine:3
          provider: {type: round9-fixture, options: {token: round9-private-provider}}
        web:
          image: alpine:3
          network_mode: none
          depends_on: [db]
          environment: {ZONE: round9-private-environment}
      """)
    try fixture.install(
      "round9-provider",
      #"""
      #!/bin/sh
      set -eu
      if [ "$2" = metadata ]; then printf '%s\n' '{"up":{},"pull":{}}'; exit 0; fi
      printf 'native provider argument = %s\n' "$4" >&2
      if [ "$3" = pull ] && [ "${FAIL_PROVIDER_PULL:-}" = 1 ]; then
        printf '%s\n' '{"type":"error","message":"resource rejected round9-private-provider"}'
      elif [ "$3" = up ]; then
        printf '%s\n' '{"type":"info","message":"starting round9-private-provider"}'
        printf '%s\n' '{"type":"rawsetenv","message":"ZONE=provider-value"}'
      fi
      """#)
    let result = try fixture.invoke(["--progress", mode, "up", "-d"], environment: environment)
    #expect(result.status == 0 && result.output.isEmpty)
    #expect(result.error.contains("overrides environment variable ZONE"))
    #expect(!result.error.contains("round9-private"))
    if mode == "json" {
      let rows = try ProgressRow.decode(result.error)
      #expect(rows.contains { $0.id == "Service db" && $0.text == "Provider update" })
      #expect(rows.contains { $0.id == "Service web" && $0.status == "Warning" })
    } else {
      #expect(!result.error.contains("Provider update"))
      #expect(!result.error.contains("native provider argument"))
    }
    let pullEnvironment = environment.merging(["FAIL_PROVIDER_PULL": "1"]) { _, supplied in supplied
    }
    let failure = try fixture.invoke(
      ["--progress", mode, "pull", "db"], environment: pullEnvironment)
    #expect(failure.status == 1 && failure.output.isEmpty)
    #expect(!failure.error.contains("round9-private"))
    #expect(failure.error.contains("resource rejected [redacted]"))

    let ignored = try fixture.invoke(
      ["--progress=json", "pull", "--quiet", "--ignore-pull-failures", "db"],
      environment: pullEnvironment)
    #expect(ignored.status == 0 && ignored.output.isEmpty)
    #expect(!ignored.error.contains("round9-private"))
    let rows = try ProgressRow.decode(ignored.error)
    #expect(rows.filter { $0.id == "Image alpine:3" }.map(\.text) == ["Pulling", "Pulled"])
    let warnings = rows.filter { $0.status == "Warning" }
    #expect(warnings.map(\.status) == ["Warning"])
    #expect(warnings.first?.text == "Provider image pull failed")
  }

  @Test(arguments: ["json", "quiet"])
  func logsExposeUnreadableDriverWarningsOnStderr(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        web:
          image: alpine:3
          network_mode: none
          logging: {driver: none}
      """)
    let created = try fixture.invoke(["--progress", "quiet", "create"])
    try #require(created.status == 0, Comment(rawValue: created.error))
    let result = try fixture.invoke(["--progress", mode, "logs"])
    #expect(result.status == 0 && result.output.isEmpty)
    if mode == "json" {
      let warnings = try ProgressRow.decode(result.error)
      #expect(warnings.map(\.status) == ["Warning"])
      #expect(warnings.first?.id == "Container progress-web-1")
      #expect(warnings.first?.text == "Configured logging driver does not support reading")
    } else {
      #expect(result.error.contains("configured logging driver does not support reading"))
    }
  }

  @Test(arguments: ["json", "quiet", "plain"])
  func dryRunReportsInitStepsProvidersAndEventsWithoutRunningThem(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        db:
          provider: {type: round9-fixture, options: {token: round9-private-provider}}
        web:
          image: alpine:3
          network_mode: none
          depends_on: [db]
          pre_start:
            - command: [round9-private-command]
      """)
    let preview = try fixture.invoke(["--progress", mode, "--dry-run", "up", "-d"])
    let events = try fixture.invoke(["--progress", mode, "--dry-run", "events"])
    for result in [preview, events] {
      #expect(result.status == 0 && result.output.isEmpty)
      #expect(!result.error.contains("round9-private"))
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("record").path))
    switch mode {
    case "json":
      let rows = try ProgressRow.decode(preview.error)
      #expect(rows.allSatisfy { $0.dryRun == true })
      #expect(rows.filter { $0.id == "Service db" }.map(\.text) == ["Creating", "Created"])
      #expect(rows.contains { $0.id == "Service web" && $0.text == "Running pre_start[0]" })
      #expect(try ProgressRow.decode(events.error).map(\.text) == ["Watching"])
    case "quiet":
      #expect(preview.error.isEmpty && events.error.isEmpty)
    default:
      #expect(preview.error.contains("[dry-run] provider round9-fixture up db"))
      #expect(preview.error.contains("[dry-run] run web.pre_start[0] x 1"))
      #expect(events.error.contains("[dry-run] watch project events"))
    }
  }

  @Test(arguments: ["auto", "plain", "tty", "quiet", "json"])
  func runKeepsDependencyProgressOutOfGuestStreams(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let project = "stream-" + UUID().uuidString.prefix(8).lowercased()
    try fixture.write(
      "compose.yaml",
      """
      name: \(project)
      services:
        prepare:
          image: alpine:3
          network_mode: none
      jobs:
        print:
          image: alpine:3
          network_mode: none
          triggers: {manual: true}
          depends_on:
            prepare:
              condition: service_completed_successfully
      """)
    let result = try fixture.invoke(["--progress", mode, "run", "--rm", "-T", "print"])
    #expect(result.status == 31)
    #expect(result.output == "APP_TOKEN=guest-value\n")
    #expect(result.error.hasSuffix("guest stderr: private-command-argument\n"))
    #expect(
      result.error.contains("native attached run progress") == (mode != "json" && mode != "quiet"))
    #expect(!result.error.contains("guest output"))
    let id = "\(project)-prepare-1"
    switch mode {
    case "json":
      let progress = result.error.split(separator: "\n").dropLast().joined(separator: "\n")
      let events = try ProgressRow.decode(progress)
      #expect(events.map(\.id) == Array(repeating: "Container \(id)", count: 6))
      #expect(
        events.map(\.text) == ["Creating", "Created", "Starting", "Started", "Waiting", "Exited"])
    case "quiet":
      #expect(result.error == "guest stderr: private-command-argument\n")
    default:
      let progress = withoutProgressColor(result.error)
      #expect(
        progress
          == [
            "Container \(id) Creating",
            "Container \(id) Created",
            "Container \(id) Starting",
            "Container \(id) Started",
            "Container \(id) Waiting",
            "Container \(id) Exited",
            "native attached run progress",
            "guest stderr: private-command-argument",
            "",
          ].joined(separator: "\n"))
      #expect(result.error.contains("\u{1B}[") == (mode == "tty"))
    }
    let flags = try fixture.read("run-flags")
    switch mode {
    case "plain": #expect(flags.contains("--progress\nplain\n"))
    case "tty": #expect(flags.contains("--progress\nansi\n"))
    case "quiet", "json": #expect(flags.contains("--progress\nnone\n"))
    default: #expect(!flags.contains("--progress\n"))
    }
  }

  @Test(arguments: ["auto", "plain", "tty", "quiet", "json"])
  func nativeBuildRoutesProgressAndRetainsDiagnostics(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let project = "build-" + UUID().uuidString.prefix(8).lowercased()
    try fixture.write(
      "compose.yaml",
      """
      name: \(project)
      services:
        app:
          image: routing-test:local
          build: {dockerfile_inline: 'FROM scratch'}
      """)
    let environment = ["COMPOSE_PROGRESS": mode]
    let result = try fixture.invoke(["build"], environment: environment)
    #expect(result.status == 0 && result.output.isEmpty)
    switch mode {
    case "json":
      let rows = try ProgressRow.decode(result.error)
      #expect(rows.map(\.text) == ["Building", "Built"])
      #expect(rows.map(\.id) == ["Image routing-test:local", "Image routing-test:local"])
      for backend in ["default", "fixture"] {
        let preview = try fixture.invoke(
          ["--dry-run", "build", "--builder", backend], environment: environment)
        try #require(preview.status == 0, Comment(rawValue: preview.error))
        let events = try ProgressRow.decode(preview.error)
        #expect(events.map(\.id) == ["Image routing-test:local", "Image app"])
        #expect(events.map(\.text) == ["Building", "Built"])
      }
    case "quiet":
      #expect(result.error.isEmpty)
    default:
      let progress = withoutProgressColor(result.error)
      #expect(progress.hasPrefix("Image routing-test:local Building\n"))
      #expect(progress.contains("native build ID: routing-test:local\n"))
      #expect(progress.contains("native build progress\n"))
      #expect(progress.hasSuffix("Image routing-test:local Built\n"))
    }
    let flags = try fixture.read("build-flags")
    if mode == "auto" {
      #expect(!flags.contains("--progress\n"))
    } else {
      #expect(flags.contains("--progress\n\(mode == "tty" ? "tty" : "plain")\n"))
    }
    try fixture.write("fail-build", "")
    let failure = try fixture.invoke(["build"], environment: environment)
    #expect(failure.status == 27 && failure.output.isEmpty)
    if mode == "json" {
      #expect(try ProgressRow.decode(failure.error).map(\.status) == ["Working", "Error"])
    } else {
      #expect(failure.error.contains("cannot build test image\n"))
    }
    let printed = try fixture.invoke(["build", "--print"], environment: environment)
    #expect(printed.status == 0 && printed.error.isEmpty)
    #expect(try JSONSerialization.jsonObject(with: Data(printed.output.utf8)) is [String: Any])
  }

  @Test(arguments: [("auto", "auto"), ("tty", "tty"), ("none", "quiet"), ("json", "rawjson")])
  func explicitBuildxBuilderKeepsCheckOutput(mode: String, expected: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let project = "bake-" + UUID().uuidString.prefix(8).lowercased()
    try fixture.write(
      "compose.yaml",
      """
      name: \(project)
      services:
        app:
          build: {dockerfile_inline: 'FROM scratch'}
      """)
    try fixture.install(
      "docker",
      #"""
      #!/bin/sh
      set -eu
      while [ "$1" != --progress ]; do shift; done
      printf '%s\n' "$2" > buildx-mode
      if [ "$2" != quiet ]; then printf 'bake progress\n' >&2; fi
      printf 'bake check output\n'
      """#)
    let result = try fixture.invoke(
      ["--progress", mode, "build", "--builder=fixture", "--check"])
    #expect(result.status == 0)
    #expect(result.output == "bake check output\n")
    if mode == "json" {
      let rows = try ProgressRow.decode(result.error)
      #expect(rows.map(\.text) == ["Building", "Built"])
      #expect(rows.map(\.id) == ["Image \(project)-app", "Image \(project)-app"])
    } else if expected == "quiet" {
      #expect(result.error.isEmpty)
    } else {
      let progress = withoutProgressColor(result.error)
      #expect(
        progress == "Image \(project)-app Building\nbake progress\nImage \(project)-app Built\n")
    }
    #expect(try fixture.read("buildx-mode") == expected + "\n")
  }

  @Test func jsonProgressKeepsGuestOutputSeparateAndRedactsBackendOutput() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }

    let result = try fixture.invoke(["--progress", "json", "up", "--no-log-prefix"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == "guest output\n")
    let events = try ProgressRow.decode(result.error)
    #expect(events.map(\.id) == Array(repeating: "Container progress-web-1", count: 4))
    #expect(events.map(\.status) == ["Working", "Done", "Working", "Done"])
    #expect(events.map(\.text) == ["Creating", "Created", "Starting", "Started"])
    #expect(events.allSatisfy { $0.dryRun == nil })
    for privateValue in [
      "private-environment-value", "private-command-argument", "native create ID",
    ] {
      #expect(!result.error.contains(privateValue))
      #expect(!result.output.contains(privateValue))
    }

    try fixture.write("held-logs", "")
    try #require(try fixture.invoke(["up", "-d"]).status == 0)
    let preview = try fixture.invoke(
      ["--dry-run", "down"], environment: ["COMPOSE_PROGRESS": "json"])
    let previews = try ProgressRow.decode(preview.error)
    #expect(preview.status == 0 && preview.output.isEmpty)
    #expect(previews.map(\.text) == ["Stopping", "Stopped", "Removing", "Removed"])
    #expect(previews.allSatisfy { $0.dryRun == true })
  }

  @Test(arguments: ["auto", "plain", "tty", "quiet", "json"])
  func lifecycleProgressKeepsBackendArgumentsPrivateOnSuccessAndFailure(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let arguments = ["--progress", mode, "create"]
    let success = try fixture.invoke(arguments, environment: ["COMPOSE_STATUS_STDOUT": "1"])
    try #require(success.status == 0, Comment(rawValue: success.error))
    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("record"))
    try fixture.write("fail-create", "")
    let failure = try fixture.invoke(arguments)
    #expect(failure.status == 27)
    for result in [success, failure] {
      #expect(result.output.isEmpty)
      #expect(!result.error.contains("private-environment-value"))
      #expect(!result.error.contains("private-command-argument"))
      #expect(!result.error.contains("native create ID"))
    }
    switch mode {
    case "json":
      #expect(try ProgressRow.decode(success.error).map(\.text) == ["Creating", "Created"])
      #expect(try ProgressRow.decode(failure.error).map(\.status) == ["Working", "Error"])
    case "quiet":
      #expect(success.error.isEmpty)
      #expect(failure.error.contains("cannot create test container progress-web-1"))
    default:
      #expect(
        withoutProgressColor(success.error)
          == "Container progress-web-1 Creating\nContainer progress-web-1 Created\n")
      #expect(success.error.contains("\u{1B}[") == (mode == "tty"))
      let error = withoutProgressColor(failure.error)
      #expect(
        error == "Container progress-web-1 Creating\nContainer progress-web-1 Error\n"
          + "cannot create test container progress-web-1\n")
    }
  }

  @Test func createErrorKeepsDottedContainerNameAndRedactsExplicitHostname() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("fail-create", "")
    let service = """
      services:
        web:
          image: alpine:3
          container_name: visible.example
          network_mode: none
      """
    for environment in ["", "\n    environment: {HOSTNAME: private-hostname}"] {
      try fixture.write("compose.yaml", service + environment)
      let result = try fixture.invoke(["--progress=plain", "create"])
      #expect(result.status == 27)
      #expect(result.error.contains("cannot create test container visible.example"))
      #expect(!result.error.contains("private-hostname"))
      #expect(!result.error.contains("HOSTNAME="))
    }
  }

  @Test(arguments: ["auto", "plain", "tty"])
  func detachedStartReportsTheContainerOnlyInProgressRows(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["--progress", mode, "up", "-d"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.isEmpty)
    #expect(
      withoutProgressColor(result.error).split(whereSeparator: \.isNewline).map(String.init)
        == ["Creating", "Created", "Starting", "Started"].map { "Container progress-web-1 \($0)" })
  }

  @Test func createReportsNetworkAndVolumeProgressWithoutNativeOutput() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        web:
          image: alpine:3
          networks: [local]
          volumes: [data:/data]
      networks: {local: {}}
      volumes: {data: {}}
      """)
    let result = try fixture.invoke(["--progress", "plain", "create"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.isEmpty)
    #expect(
      result.error.split(separator: "\n").map(String.init) == [
        "Network progress_local Creating", "Network progress_local Created",
        "Volume progress_data Creating", "Volume progress_data Created",
        "Container progress-web-1 Creating", "Container progress-web-1 Created",
      ])
  }

  @Test(arguments: ["auto", "plain", "tty"])
  func overlappingLifecycleOperationsKeepWholeTerminalRows(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let a = "progress-a-1"
    let b = "progress-b-1"
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        a: {image: 'alpine:3'}
        b: {image: 'alpine:3'}
      """)
    try fixture.write(
      "record",
      [("a", a), ("b", b)].map { service, id in
        """
        {"id":"\(id)","configuration":{"labels":{
          "com.docker.compose.project":"progress","com.docker.compose.service":"\(service)",
          "com.docker.compose.config-hash":"fixture"
        }},"status":{"state":"running"}}
        """
      }.joined(separator: ","))
    try #require(
      mkfifo(fixture.directory.appendingPathComponent("concurrent-kill").path, 0o600) == 0)
    let terminal = try ProgressTerminal(
      fixture.child(["--parallel", "2", "--progress", mode, "kill"]))
    defer { terminal.close() }
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 0)
    let lines = withoutProgressColor(terminal.output).split(whereSeparator: \.isNewline)
      .map(String.init)
    if mode == "plain" {
      #expect(Set(lines.prefix(2)) == ["Container \(a) Killing", "Container \(b) Killing"])
      #expect(Set(lines.suffix(2)) == ["Container \(a) Killed", "Container \(b) Killed"])
      #expect(lines.count == 4)
      #expect(!terminal.output.contains("\u{1B}["))
    } else {
      #expect(terminal.output.contains("[+] kill 0/2"))
      #expect(terminal.output.contains("\u{1B}[3A"))
      let frame = terminal.progressRows.suffix(3)
      #expect(frame.first == "[+] kill 2/2")
      #expect(frame.contains { $0.contains("Container \(a) Killed ") })
      #expect(frame.contains { $0.contains("Container \(b) Killed ") })
    }
    #expect(try terminal.restored())
  }

  @Test(arguments: [false, true])
  func ttyProgressRepaintsElapsedTimeAndLeavesItsFinalStatus(fails: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let gate = fixture.directory.appendingPathComponent("create-gate").path
    try #require(mkfifo(gate, 0o600) == 0)
    let gateDescriptor = open(gate, O_RDWR | O_NONBLOCK)
    try #require(gateDescriptor >= 0)
    let release = FileHandle(fileDescriptor: gateDescriptor, closeOnDealloc: true)
    defer { try? release.close() }
    if fails { try fixture.write("fail-create", "") }
    let terminal = try ProgressTerminal(
      fixture.child(["--progress=tty", "up", "-d"]), columns: 40)
    defer { terminal.close() }
    try terminal.expect("[+] up 0/1")
    try terminal.expectElapsedProgress()
    try release.write(contentsOf: Data("finish\n".utf8))
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == (fails ? 27 : 0))
    #expect(terminal.output.contains("\u{1B}[2A"))
    #expect(!terminal.output.contains("private-environment-value"))
    #expect(!terminal.output.contains("private-command-argument"))
    #expect(!terminal.output.contains("native create ID"))
    let rows = terminal.progressRows
    #expect(rows.allSatisfy { $0.utf8.count < 40 })
    #expect(rows.dropLast().last == "[+] up 1/1")
    #expect(rows.last?.contains(fails ? "Error " : "Started ") == true)
    if fails {
      #expect(terminal.output.contains("cannot create test container progress-web-1"))
    }
  }

  @Test func ttyKeepsAttachedGuestOutputOutsideTheRepaintScreen() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let terminal = try ProgressTerminal(
      fixture.child(["--progress=tty", "run", "--rm", "-T", "web"]))
    defer { terminal.close() }
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 31)
    #expect(terminal.output.contains("APP_TOKEN=guest-value"))
    #expect(terminal.output.contains("guest stderr: private-command-argument"))
    #expect(!terminal.output.contains("\u{1B}[2K"))
  }

  @Test(arguments: ["run", "exec"])
  func quietTerminalPreservesGuestControlBytesAndRestoresOutput(_ command: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let args = try fixture.attachedArguments(command)
    let terminal = try ProgressTerminal(
      fixture.child(
        ["--ansi", "never", "--progress", "quiet"] + args,
        environment: ["GUEST_TERMINAL": "1"]))
    defer { terminal.close() }
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 47, Comment(rawValue: terminal.output))
    #expect(terminal.output == "guest\r\n\u{1B}[?25l\u{1B}[K\r\u{1B}[?25h\r\r\nraw\nerror\r")
    #expect(try terminal.restored())
  }

  @Test func interactiveExecRejectsRedirectedInputForAnExplicitTerminal() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    var args = try fixture.attachedArguments("exec")
    args.insert("--no-tty=false", at: 1)
    let result = try fixture.invoke(args, environment: ["GUEST_TERMINAL": "1"])
    #expect(result.status == 1)
    #expect(result.error.contains("stdin is not a terminal"))
  }

  @Test func foregroundHookForwardsOutputWithTOSTOP() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        web:
          image: alpine:3
          network_mode: none
          post_start:
            - command: [terminal-hook]
      """)
    let terminal = try ProgressTerminal(
      fixture.child(["--progress", "quiet", "up", "--no-attach", "web", "web"]),
      controlling: true, stopBackgroundOutput: true)
    defer { terminal.close() }

    try terminal.expect("job exited 42")
    #expect(terminal.output.contains("hook stdout\r\n"))
    #expect(terminal.output.contains("hook stderr\r\n"))
    #expect(
      terminal.output.contains("post_start[0] for container progress-web-1 exited with status 42"))
    #expect(try terminal.restored())
  }

  @Test(arguments: ["run", "exec"])
  func resizingTheForegroundTerminalReachesTheGuest(_ command: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let child = fixture.child(
      try fixture.attachedArguments(command), environment: ["GUEST_TERMINAL": "resize"])
    let terminal = try ProgressTerminal(child, controlling: true)
    defer { terminal.close() }
    try terminal.expect("resize ready")
    try terminal.resize(rows: 41, columns: 97)
    try terminal.expect("guest size 41 97")
    try terminal.expect("job exited 0")
    #expect(try terminal.restored())
  }

  @Test(arguments: ["run", "exec"])
  func interruptedTerminalReapsAnUnresponsiveClient(_ command: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let child = fixture.child(
      try fixture.attachedArguments(command), environment: ["GUEST_TERMINAL": "cancel"])
    let terminal = try ProgressTerminal(child)
    defer { terminal.close() }
    try terminal.expect("cancel ready")
    let client = try #require(pid_t(fixture.read("terminal-pid")))
    try #require(kill(child.processIdentifier, SIGTERM) == 0)
    try terminal.waitForExit()
    #expect(child.terminationReason == .exit && child.terminationStatus == 143)
    #expect(kill(client, 0) == -1 && errno == ESRCH)
    #expect(try terminal.restored())
  }

  @Test(arguments: ["quiet", "none"])
  func quietSuppressesProgressWhileKeepingLogsAndFailureDiagnostics(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }

    let result = try fixture.invoke(
      ["--progress", mode, "up", "--no-log-prefix"], environment: ["COMPOSE_PROGRESS": "json"])
    #expect(result.status == 0 && result.output == "guest output\n" && result.error.isEmpty)
    try fixture.write("held-logs", "")
    try #require(try fixture.invoke(["up", "-d"]).status == 0)
    try fixture.write("fail-stop", "")
    let failure = try fixture.invoke(["--progress", mode, "stop"])
    #expect(failure.status == 27 && failure.output.isEmpty)
    #expect(failure.error.contains("cannot stop test container"))
    let json = try fixture.invoke(["--progress", "json", "stop"])
    #expect(json.status == 27 && json.output.isEmpty)
    #expect(try ProgressRow.decode(json.error).map(\.status) == ["Working", "Error"])
  }

  @Test(arguments: ["plain", "tty", "json", "quiet"])
  func emptyKillAndRemoveUseTheStatusStream(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "COMPOSE_STATUS_STDOUT=true\n")
    for (command, message) in [("kill", "No container to kill"), ("rm", "No stopped containers")] {
      let arguments = ["--progress", mode, command, "web"]
      let defaultStream = try fixture.invoke(arguments)
      #expect(defaultStream.status == 0)
      #expect(defaultStream.output.isEmpty && defaultStream.error == message + "\n")
      let stdout = try fixture.invoke(arguments, environment: ["COMPOSE_STATUS_STDOUT": "TRUE"])
      #expect(stdout.status == 0)
      #expect(stdout.output == message + "\n" && stdout.error.isEmpty)
      let invalid = try fixture.invoke(arguments, environment: ["COMPOSE_STATUS_STDOUT": "yes"])
      #expect(invalid.status == 0)
      #expect(invalid.output.isEmpty && invalid.error == message + "\n")
    }
  }

  @Test func killWithARunningOneOffReportsResourceProgressOnStderr() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let id = "progress-web-run-" + UUID().uuidString.lowercased()
    try fixture.write(
      "record",
      """
      {"id":"\(id)","configuration":{"labels":{
        "com.docker.compose.project":"progress","com.docker.compose.service":"web",
        "com.docker.compose.oneoff":"True","com.docker.compose.config-hash":"fixture"
      }},"status":{"state":"running"}}
      """)
    let result = try fixture.invoke(
      ["--progress", "json", "kill", "web"], environment: ["COMPOSE_STATUS_STDOUT": "true"])
    #expect(result.status == 0 && result.output.isEmpty)
    let events = try ProgressRow.decode(result.error)
    #expect(events.map(\.id) == ["Container \(id)", "Container \(id)"])
    #expect(events.map(\.text) == ["Killing", "Killed"])
    #expect(try fixture.read("calls") == "kill \(id)\n")
  }

  @Test func statusRoutingKeepsCommandJSONAndStructuredErrorsSeparate() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let environment = ["COMPOSE_STATUS_STDOUT": "1", "COMPOSE_PROGRESS": "json"]
    let config = try fixture.invoke(["config", "--format", "json"], environment: environment)
    #expect(config.status == 0 && config.error.isEmpty)
    #expect(try JSONSerialization.jsonObject(with: Data(config.output.utf8)) is [String: Any])
    let failure = try fixture.invoke(
      ["up", "--wait-timeout=-1"], environment: environment)
    #expect(failure.status == 1 && failure.output.isEmpty)
    let diagnostic = try JSONDecoder().decode(
      ProgressDiagnosticRow.self, from: Data(failure.error.utf8))
    #expect(diagnostic.error)
    #expect(diagnostic.message == "--wait-timeout must be a non-negative integer")
    let invalid = try fixture.invoke(["--progress=json", "config", "--file=missing"])
    #expect(invalid.status == 1 && invalid.output.isEmpty)
    #expect(invalid.error == "unknown flag: --file\n")
  }

  @Test func conflictingANSIAndProgressModesFailBeforeReadingTheProject() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "invalid: [")
    for (ansi, progress, message) in [
      ("never", "tty", "can't use --progress tty while ANSI support is disabled"),
      ("always", "plain", "can't use --progress plain while ANSI support is forced"),
    ] {
      let result = try fixture.invoke(
        ["--ansi", ansi, "up"], environment: ["COMPOSE_PROGRESS": progress])
      #expect(result.status == 1 && result.output.isEmpty && result.error == message + "\n")
    }
    let priority = try fixture.invoke(
      ["--ansi=never", "--progress=tty", "up", "--detach", "--watch"],
      environment: ["COMPOSE_PARALLEL_LIMIT": "invalid"])
    #expect(priority.status == 1 && priority.output.isEmpty)
    #expect(priority.error == "can't use --progress tty while ANSI support is disabled\n")
  }

  @Test func legacyANSIAndProgressRespectTheirScope() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "COMPOSE_ANSI=always\nCOMPOSE_PROGRESS=plain\n")
    let inherited = try fixture.invoke(["--no-ansi", "--progress=tty", "config", "-q"])
    #expect(inherited.status == 0 && inherited.output.isEmpty)
    #expect(inherited.error.contains("--no-ansi is deprecated"))
    let explicit = try fixture.invoke(
      ["--no-ansi", "--ansi=auto", "--progress=tty", "config", "-q"])
    #expect(explicit.status == 1 && explicit.output.isEmpty)
    #expect(explicit.error.contains("ANSI support is disabled"))
    let legacyConflict = try fixture.invoke(["--ansi=always", "--no-ansi", "config", "-q"])
    #expect(legacyConflict.status == 1 && legacyConflict.output.isEmpty)
    #expect(legacyConflict.error.contains(#"cannot specify DEPRECATED "--no-ansi" and "--ansi""#))
    let buildConflict = try fixture.invoke(
      ["--ansi=never", "--progress=plain", "build", "--progress=tty", "--print"])
    #expect(buildConflict.status == 1 && buildConflict.output.isEmpty)
    #expect(buildConflict.error == "can't use --progress tty while ANSI support is disabled\n")
  }

  @Test func invalidProgressAndTypedOptionsRedactArguments() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    for (arguments, expected) in [
      (["--progress=placeholder", "config"], "unsupported --progress value"),
      (["--parallel=placeholder", "config"], "invalid --parallel value"),
      (["-Zplaceholder", "config"], "unknown shorthand flag: 'Z'"),
    ] {
      let result = try fixture.invoke(arguments, environment: ["COMPOSE_PROGRESS": "json"])
      #expect(result.status == 1 && result.output.isEmpty)
      #expect(result.error == expected + "\n")
    }
  }

  @Test func autoProgressWithANSIDisabledUsesPlainNativeProgress() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["--ansi=never", "--progress=auto", "run", "--rm", "-T", "web"])
    #expect(result.status == 31 && result.output == "APP_TOKEN=guest-value\n")
    #expect(try fixture.read("run-flags").contains("--progress\nplain\n"))
  }

  @Test func legacySubcommandAliasesReachTheirCommands() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let down = try fixture.invoke(["down", "--volume", "--rmi=invalid"])
    #expect(down.status == 1 && down.output.isEmpty)
    #expect(down.error.contains("--rmi"))
    let help = try fixture.invoke(["down", "--volume=false", "--help"])
    #expect(help.status == 0 && help.output.hasPrefix("Usage:  container compose down "))

    for alias in ["--y", "--y=false"] {
      let publish = try fixture.invoke(["publish", alias])
      #expect(publish.status == 1 && publish.output.isEmpty)
      #expect(publish.error.contains("'container compose publish' requires 1 argument"))
    }
    let bridge = try fixture.invoke(["bridge", "convert", "--y", "--help"])
    #expect(bridge.status == 1 && bridge.error == "unknown flag: --y\n")
  }

  @Test func upReportsTheFirstIncompatibleFlagPair() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "up", "--build", "--no-build", "--abort-on-container-exit", "--abort-on-container-failure",
    ])
    #expect(result.status == 1 && result.output.isEmpty)
    #expect(
      result.error
        == "--abort-on-container-failure cannot be combined with --abort-on-container-exit\n")
  }

  @Test func pullReportsSkippedServiceAndDependentImages() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        local:
          build: .
        offline:
          image: offline:1
          pull_policy: never
          pre_start: [{image: 'ignored:1', command: [no]}]
        cached:
          image: cached:1
          pull_policy: missing
          pre_start: [{image: 'init:1', command: [prepare]}]
        buildable:
          image: source:1
          build: .
      """)
    let args = ["pull", "--ignore-buildable"]
    let json = try fixture.invoke(["--progress=json"] + args)
    try #require(json.status == 0 && json.output.isEmpty, Comment(rawValue: json.error))
    let entries = try ProgressRow.decode(json.error)
    #expect(entries.allSatisfy { $0.text == "Skipped" && $0.status == "Done" })
    #expect(
      entries.map(\.id).sorted() == [
        "Image cached:1", "Image init:1", "Image offline:1", "Image source:1", "local",
      ])
    #expect(entries.first { $0.id == "local" }?.details == "No image to be pulled")
    #expect(entries.first { $0.id == "Image offline:1" }?.details == nil)
    #expect(entries.first { $0.id == "Image source:1" }?.details == "Image can be built")
    #expect(entries.filter { $0.details == "Image is already present locally" }.count == 2)
    let quiet = try fixture.invoke(["--progress=quiet"] + args)
    #expect(quiet.status == 0 && quiet.output.isEmpty && quiet.error.isEmpty)
    let quietLayers = try fixture.invoke(["--progress=json"] + args + ["--quiet"])
    #expect(
      try ProgressRow.decode(quietLayers.error).map(\.id).sorted() == entries.map(\.id).sorted())
    let preview = try fixture.invoke(["--dry-run", "--progress=plain"] + args)
    #expect(preview.status == 0 && preview.output.isEmpty)
    #expect(preview.error.contains("Image init:1 Skipped Image is already present locally"))
  }

  @Test(arguments: [true, false])
  func pushPreviewReportsServicesAndTagsEvenWithoutLayerProgress(quiet: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        local: {build: .}
        remote: {image: remote:1}
        app:
          build: {context: ., tags: [absent:1]}
          image: local:1
      """)
    let digest = "sha256:" + String(repeating: "0", count: 63) + "1"
    try fixture.write(
      "state.json",
      """
      {"docker.io/library/local:1":{"digest":"\(digest)","mediaType":"application/vnd.oci.image.index.v1+json","size":200}}
      """)
    let args = ["--dry-run", "push", "--ignore-missing"] + (quiet ? ["-q"] : [])
    let result = try fixture.invoke(["--progress=json"] + args)
    try #require(result.status == 0 && result.output.isEmpty, Comment(rawValue: result.error))
    let entries = try ProgressRow.decode(result.error)
    let skipped = entries.filter { $0.text == "Skipped" && $0.status == "Done" }
    #expect(skipped.map(\.id).sorted() == ["absent:1", "local", "remote"])
    #expect(skipped.first { $0.id == "absent:1" }?.details == "No local image")
    #expect(entries.filter { $0.id == "local:1" }.map(\.text) == ["Pushing", "Pushed"])
    let silent = try fixture.invoke(["--progress=quiet"] + args)
    #expect(silent.status == 0 && silent.output.isEmpty && silent.error.isEmpty)
  }

  @Test func emptyPullPolicyClearsAnEarlierOverride() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      "services: {web: {image: 'alpine:3', pull_policy: never}}")
    let base = ["--progress=plain", "--dry-run", "pull"]
    let forced = try fixture.invoke(base + ["--policy=always"])
    #expect(forced.status == 0 && forced.error.contains("image pull"))
    let reset = try fixture.invoke(base + ["--policy=always", "--policy="])
    #expect(reset.status == 0 && reset.output.isEmpty)
    #expect(!reset.error.contains("image pull"))
    let defaultPolicy = try fixture.invoke(base)
    #expect(defaultPolicy.status == 0 && reset.error == defaultPolicy.error)

    let up = try fixture.invoke(["--dry-run", "up", "--pull="])
    #expect(up.status == 1 && up.error.contains("invalid pull policy"))
  }

  @Test func versionAndHelpSkipProjectAndProgressValidation() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let environment = ["COMPOSE_PROGRESS": "invalid", "COMPOSE_ENV_FILES": "missing.env"]
    let version = try fixture.invoke(
      ["--progress=invalid", "--no-ansi", "--ansi=always", "version"], environment: environment)
    #expect(version.status == 0 && version.output == "Apple Container Compose version 0.1.0\n")
    #expect(version.error.isEmpty)
    let structured = try fixture.invoke(
      ["--version", "version", "-fjson"], environment: environment)
    #expect(structured.status == 0 && structured.error.isEmpty)
    #expect(
      try JSONDecoder().decode([String: String].self, from: Data(structured.output.utf8))
        == ["version": "0.1.0"])
    let short = try fixture.invoke(
      ["version", "--short", "--format=json"], environment: environment)
    #expect(short.status == 0 && short.output == "0.1.0\n" && short.error.isEmpty)
    let alias = try fixture.invoke(["-v=true"], environment: environment)
    #expect(alias.status == 0 && alias.output == version.output && alias.error.isEmpty)
    let help = try fixture.invoke(["--version", "up", "--help"], environment: environment)
    #expect(help.status == 0 && help.output.hasPrefix("Usage:  container compose up "))
    #expect(help.error.isEmpty)
    let nestedHelp = try fixture.invoke(["bridge", "unknown", "--help"], environment: environment)
    #expect(
      nestedHelp.status == 0 && nestedHelp.output.hasPrefix("Usage:  container compose bridge "))
    #expect(nestedHelp.error.isEmpty)
  }

  @Test func dryRunConfigUsesDefaultFormatAndPreservesOutputFile() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let rendered = try fixture.invoke(["--dry-run", "config", "--format="])
    #expect(rendered.status == 0 && rendered.output.contains("name: progress"))
    try fixture.write("saved.yaml", "original\n")
    let arguments = ["config", "--dry-run", "--format=", "-o", "saved.yaml"]
    let preview = try fixture.invoke(["--progress=json"] + arguments)
    #expect(preview.status == 0 && preview.output.isEmpty)
    #expect(try fixture.read("saved.yaml") == "original\n")
    let events = try ProgressRow.decode(preview.error)
    #expect(events.map(\.text) == ["Writing"] && events.first?.dryRun == true)
    #expect(!preview.error.contains("saved.yaml"))
    let quiet = try fixture.invoke(["--progress=quiet"] + arguments)
    #expect(quiet.status == 0 && quiet.output.isEmpty && quiet.error.isEmpty)
    let wait = try fixture.invoke(["--dry-run", "wait", "web"])
    #expect(wait.status == 1 && wait.output.isEmpty)
    #expect(wait.error == "wait is not supported in dry-run mode\n")
  }

  @Test func abortOnExitReportsComposeProgressAndRetainsGuestOutput() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["--progress", "json", "up", "--abort-on-container-exit", "--no-log-prefix"],
      environment: ["COMPOSE_STATUS_STDOUT": "true"])
    #expect(result.status == 0 && result.output == "guest output\n")
    let event = try #require(try ProgressRow.decode(result.error).last)
    #expect(event.id == "Compose" && event.status == "Working" && event.text == "Stopping")
    #expect(event.details == "Aborting on container exit...")
  }

  @Test(arguments: [
    ("tty", SIGINT), ("auto", SIGTERM), ("plain", SIGINT), ("json", SIGTERM), ("quiet", SIGINT),
  ])
  func cancellationReportsStatusWithoutMixingGuestAndProgressStreams(mode: String, signal: Int32)
    throws
  {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    try fixture.write("captured-stderr", "")
    let stderr = try FileHandle(
      forWritingTo: fixture.directory.appendingPathComponent("captured-stderr"))
    defer { try? stderr.close() }
    let terminal = try ProgressTerminal(
      fixture.child(
        ["--progress", mode, "up", "--no-log-prefix"],
        environment: ["COMPOSE_STATUS_STDOUT": "1"]),
      stderr: stderr)
    defer { terminal.close() }
    try terminal.expect("guest output")
    try #require(kill(terminal.child.processIdentifier, signal) == 0)
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 130)
    let progress = try fixture.read("captured-stderr")
    #expect(!progress.contains("guest output"))
    #expect(terminal.output.contains("Gracefully Stopping...") == (mode == "tty"))
    #expect(!terminal.output.contains("native create ID"))
    #expect(try fixture.read("signals") == "TERM progress-web-1\n")
    switch mode {
    case "tty": #expect(!progress.contains("Gracefully Stopping..."))
    case "quiet": #expect(progress.isEmpty)
    case "json":
      let events = try ProgressRow.decode(progress)
      let shutdown = try #require(events.first { $0.id == "Compose" })
      #expect(shutdown.status == "Working" && shutdown.text == "Stopping")
      #expect(shutdown.details == "Gracefully Stopping... press Ctrl+C again to force")
      #expect(events.last?.text == "Stopped")
    default: #expect(progress.contains("Gracefully Stopping..."))
    }
  }

  @Test(arguments: [true, false])
  func foregroundForcesOnlyProjectServiceContainers(secondSignal: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let project = "force-stop-" + UUID().uuidString.prefix(8).lowercased()
    let id = project + "-web-1"
    defer {
      try? FileManager.default.removeItem(
        at: fixture.directory.appendingPathComponent("extra-records"))
      _ = try? fixture.invoke(["-p", project, "down"])
    }
    try fixture.write("held-logs", "")
    try fixture.write("hold-graceful", "")
    let config = try fixture.read("compose.yaml").replacingOccurrences(
      of: "network_mode: none", with: "network_mode: none\n    stop_signal: SIGUSR1")
    try fixture.write(
      "compose.yaml", config + "\n  sidecar:\n    image: alpine:3\n    network_mode: none\n")
    let terminal = try ProgressTerminal(
      fixture.child([
        "-p", project, "--progress", "tty", "up", "--timeout", secondSignal ? "60" : "0",
        "--no-log-prefix", "web",
      ]))
    defer { terminal.close() }
    try terminal.expect("w Toggle watch")
    try terminal.expect("guest output")
    #expect(try !terminal.restored())
    let running = try fixture.read("record")
    let unrelated = running.replacingOccurrences(of: id, with: "unrelated-web-1")
      .replacingOccurrences(
        of: "\"com.docker.compose.project\":\"\(project)\"",
        with: "\"com.docker.compose.project\":\"unrelated\"")
    let oneOff = running.replacingOccurrences(of: id, with: project + "-run-1")
      .replacingOccurrences(
        of: "\"com.docker.compose.oneoff\":\"False\"",
        with: "\"com.docker.compose.oneoff\":\"True\"")
    let sidecar = running.replacingOccurrences(of: id, with: project + "-sidecar-1")
      .replacingOccurrences(
        of: "\"com.docker.compose.service\":\"web\"",
        with: "\"com.docker.compose.service\":\"sidecar\"")
    try fixture.write("extra-records", ",\(unrelated),\(oneOff),\(sidecar)")
    try #require(kill(terminal.child.processIdentifier, SIGINT) == 0)
    if secondSignal {
      try fixture.waitForFile("signals")
      #expect(try fixture.read("signals") == "SIGUSR1 \(id)\n")
      #expect(terminal.child.isRunning)
      #expect(try terminal.restored())
      try #require(kill(terminal.child.processIdentifier, SIGINT) == 0)
      try terminal.expect("Forcefully Stopping...")
    }
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 130)
    #expect(try fixture.read("signals") == "SIGUSR1 \(id)\nKILL \(id)\n")
  }

  @Test(arguments: [
    ["--abort-on-container-exit"], ["--abort-on-container-failure"], ["--exit-code-from", "web"],
  ])
  func menuCanDetachWhileMonitoringContainerExits(flags: [String]) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    let terminal = try ProgressTerminal(
      fixture.child(["--progress", "tty", "up", "--no-log-prefix"] + flags))
    defer { terminal.close() }
    try terminal.expect("d Detach")
    try terminal.expect("guest output")
    try terminal.send("d")
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 0)
    #expect(try fixture.read("record").contains("\"state\":\"running\""))
    #expect(try !fixture.read("calls").contains("stop\n"))
    #expect(try terminal.restored())
  }

  @Test(arguments: [
    ["--abort-on-container-exit"], ["--abort-on-container-failure"], ["--exit-code-from", "web"],
  ])
  func menuWatchMonitorsTheReplacementExit(flags: [String]) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    let terminal = try ProgressTerminal(
      fixture.child(["--progress", "tty", "up", "--menu", "--no-log-prefix"] + flags))
    defer { terminal.close() }
    try terminal.expect("guest output")
    try #require(terminal.output.contains("w Toggle watch"), Comment(rawValue: terminal.output))
    try terminal.send("w")
    try terminal.expect("Watch enabled")
    try fixture.write("watched.txt", "updated\n")
    try terminal.expect("Restarted")
    try terminal.send("w")
    try terminal.expect("Watch disabled")
    #expect(try fixture.read("calls") == "start\nkill progress-web-1\nstart\n")
    #expect(try fixture.read("signals") == "TERM progress-web-1\n")
    let gate = fixture.directory.appendingPathComponent("done-\(try fixture.read("current"))")
    let finish = try FileHandle(forUpdating: gate)
    defer { try? finish.close() }
    try finish.write(contentsOf: Data("37\n".utf8))
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 37, Comment(rawValue: terminal.output))
    #expect(try fixture.read("signals") == "TERM progress-web-1\n")
    #expect(try fixture.read("record").contains("\"state\":\"stopped\""))
    #expect(try terminal.restored())
  }

  @Test(arguments: ["keyboard", "signal", "background"])
  func menuRestoresTerminalAcrossJobControl(mode: String) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    let terminal = try ProgressTerminal(
      fixture.child(["--progress", "tty", "up", "--no-log-prefix"]), controlling: true)
    defer { terminal.close() }
    try terminal.expect("d Detach")
    try terminal.expect("guest output")
    #expect(try !terminal.restored())

    if mode == "signal" {
      try terminal.jobCommand("suspend")
    } else {
      try terminal.send("\u{1a}")
    }
    try terminal.expect("job suspended")
    #expect(try terminal.restored())
    #expect(try fixture.read("record").contains("\"state\":\"running\""))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("signals").path))
    if mode == "background" {
      try terminal.jobCommand("background")
      try terminal.expect("job continued in background")
      try terminal.send("?\n")
      try terminal.expect("?\r\n")
      #expect(try terminal.restored())
    }
    try terminal.jobCommand("foreground")
    try terminal.expect("job has foreground")
    try terminal.send("?")
    try terminal.expect("q Stop  h Help")
    #expect(try !terminal.restored())
    try terminal.send("\u{03}")
    try terminal.expect("job exited 130")
    #expect(try terminal.restored())
    #expect(try fixture.read("signals") == "TERM progress-web-1\n")
  }

  @Test func menuIgnoresRedirectedInputEvenWhenExplicitlyEnabled() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["--progress", "tty", "up", "--menu", "--no-log-prefix"],
      environment: ["COMPOSE_MENU": "true"], input: "q\n")
    #expect(result.status == 0)
    #expect(result.output.contains("guest output"))
    #expect(!result.error.contains("Toggle watch"))
    #expect(try !fixture.read("calls").contains("stop\n"))
  }

  @Test(arguments: [true, false])
  func upWatchWithRedirectedInputHonorsLogSelectionAndStopsOnInterrupt(attach: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    try fixture.write("watch-output", "")
    try fixture.write("watch-diagnostics", "")
    let child = fixture.child([
      "up", "--watch", attach ? "--attach" : "--no-attach", "web", "--no-log-prefix",
    ])
    let output = try FileHandle(
      forWritingTo: fixture.directory.appendingPathComponent("watch-output"))
    let diagnostics = try FileHandle(
      forWritingTo: fixture.directory.appendingPathComponent("watch-diagnostics"))
    defer {
      try? output.close()
      try? diagnostics.close()
    }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = diagnostics
    try child.run()
    defer {
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
    }
    if attach { try fixture.waitForFile("watch-output") }
    let poll = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + .seconds(8)
    while try !fixture.read("watch-diagnostics").contains("Watch enabled"), child.isRunning,
      DispatchTime.now() < deadline
    {
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    }
    try #require(try fixture.read("watch-diagnostics").contains("Watch enabled"))
    try #require(kill(child.processIdentifier, SIGINT) == 0)
    try fixture.waitForFile("signals")
    child.waitUntilExit()
    #expect(child.terminationStatus == 130)
    #expect(try fixture.read("watch-output").contains("guest output") == attach)
    #expect(try fixture.read("signals") == "TERM progress-web-1\n")
  }

  @Test func upWatchReturnsAnInitialSyncFailure() throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        web:
          image: alpine:3
          network_mode: none
          develop:
            watch:
              - path: watched.txt
                action: sync
                target: /app/watched.txt
                initial_sync: true
      """)
    let result = try fixture.invoke(["up", "--watch"])
    #expect(result.status != 0)
    #expect(
      result.error.contains("container exec exited with status 91"), Comment(rawValue: result.error)
    )
  }

  @Test(arguments: [true, false])
  func menuControlsAttachedSessionsAndRestoresTerminalMode(attach: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    let selection = attach ? [] : ["--no-attach", "web"]
    let terminal = try ProgressTerminal(
      fixture.child(
        ["--progress", "tty", "up", "--no-log-prefix"] + selection,
        environment: ["COMPOSE_MENU": "1"]))
    defer { terminal.close() }
    try terminal.expect("w Toggle watch")
    if attach { try terminal.expect("guest output") }
    try terminal.send("l")
    try terminal.expect(attach ? "guest output" : "No services are attached")
    try terminal.send("w")
    try terminal.expect("Watch enabled")
    try fixture.write("watched.txt", "changed\n")
    try terminal.expect("Restarting web")
    try terminal.expect("Restarted")
    #expect(try fixture.read("calls") == "start\nkill progress-web-1\nstart\n")
    #expect(try fixture.read("signals") == "TERM progress-web-1\n")
    #expect(try fixture.read("record").contains("\"state\":\"running\""))
    try terminal.send("w")
    try terminal.expect("Watch disabled")
    try terminal.send("?")
    try terminal.expect("q Stop  h Help")
    try terminal.send("q")
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 0)
    #expect(terminal.output.contains("guest output") == attach)
    #expect(try fixture.read("calls") == "start\nkill progress-web-1\nstart\nkill progress-web-1\n")
    #expect(try fixture.read("signals") == "TERM progress-web-1\nTERM progress-web-1\n")
    #expect(try fixture.read("record").contains("\"state\":\"stopped\""))
    #expect(try terminal.restored())
  }

  @Test(arguments: [[], ["--watch"], ["web"]])
  func silentForegroundEndsWhenTheServiceExits(flags: [String]) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write("held-logs", "")
    try fixture.write(
      "compose.yaml",
      """
      name: progress
      services:
        web:
          image: alpine:3
          network_mode: none
          attach: false
          develop:
            watch: [{action: restart, path: watched.txt}]
      """)
    let terminal = try ProgressTerminal(
      fixture.child(["--progress", "tty", "up", "--menu"] + flags))
    defer { terminal.close() }
    try terminal.expect("q Stop  h Help")
    try terminal.send("l")
    try terminal.expect("No services are attached")
    try terminal.send("?")
    try terminal.expect("q Stop  h Help")
    let gate = fixture.directory.appendingPathComponent("done-\(try fixture.read("current"))")
    let finish = try FileHandle(forUpdating: gate)
    defer { try? finish.close() }
    try finish.write(contentsOf: Data("37\n".utf8))
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 0, Comment(rawValue: terminal.output))
    #expect(!terminal.output.contains("guest output"))
    #expect(!terminal.output.contains("Aborting"))
    #expect(try fixture.read("calls") == "start\n")
    #expect(try fixture.read("record").contains("\"state\":\"stopped\""))
    #expect(try terminal.restored())
  }

  @Test(arguments: [true, false])
  func explicitMenuFlagOverridesEnvironment(enabled: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    if enabled { try fixture.write("held-logs", "") }
    let terminal = try ProgressTerminal(
      fixture.child(
        ["--progress", "tty", "up", "--menu=\(enabled)"],
        environment: ["COMPOSE_MENU": enabled ? "0" : "1"]))
    defer { terminal.close() }
    if enabled {
      try terminal.expect("d Detach")
      try terminal.send("d")
    }
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 0)
    #expect(terminal.output.contains("Toggle watch") == enabled)
    #expect(try !fixture.read("calls").contains("stop\n"))
    #expect(try terminal.restored())
  }

  @Test(arguments: [true, false])
  func dotenvDisablesMenuUnlessOverriddenInTheShell(overridden: Bool) throws {
    let fixture = try ProgressFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "COMPOSE_MENU=false\n")
    if overridden { try fixture.write("held-logs", "") }
    let terminal = try ProgressTerminal(
      fixture.child(
        ["--progress", "tty", "up"], environment: overridden ? ["COMPOSE_MENU": "T"] : [:]))
    defer { terminal.close() }
    if overridden {
      try terminal.expect("d Detach")
      try terminal.send("d")
    }
    try terminal.waitForExit()
    #expect(terminal.child.terminationStatus == 0)
    #expect(terminal.output.contains("Toggle watch") == overridden)
  }
}

private func withoutProgressColor(_ text: String) -> String {
  text.replacingOccurrences(of: "\u{1B}\\[[0-9]+m", with: "", options: .regularExpression)
}

private struct ProgressDiagnosticRow: Decodable {
  let error: Bool
  let message: String
}

private struct ProgressRow: Decodable {
  let id: String
  let status: String
  let text: String
  let details: String?
  let dryRun: Bool?

  private enum CodingKeys: String, CodingKey {
    case id, status, text, details
    case dryRun = "dry-run"
  }

  static func decode(_ lines: String) throws -> [Self] {
    try lines.split(separator: "\n").map {
      try JSONDecoder().decode(Self.self, from: Data($0.utf8))
    }
  }
}

private struct ProgressFixture {
  let directory: URL
  let binary: URL

  init() throws {
    let files = FileManager.default
    binary = try composeExecutable()
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    try write(
      "compose.yaml",
      """
      name: progress
      services:
        web:
          image: alpine:3
          network_mode: none
          environment:
            APP_TOKEN: private-environment-value
          command: [private-command-argument]
          develop:
            watch:
              - action: restart
                path: watched.txt
      """)
    try write("watched.txt", "initial\n")
    try install("container", Self.backend)
  }

  func remove() {
    if FileManager.default.fileExists(atPath: directory.appendingPathComponent("held-logs").path) {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent("fail-stop"))
      _ = try? invoke(["down"])
    }
    try? FileManager.default.removeItem(at: directory)
  }

  func write(_ name: String, _ content: String) throws {
    try Data(content.utf8).write(to: directory.appendingPathComponent(name))
  }

  func install(_ name: String, _ script: String) throws {
    try write(name, script)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent(name).path)
  }

  func read(_ name: String) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
  }

  func waitForFile(_ name: String) throws {
    let deadline = DispatchTime.now() + .seconds(8)
    let poll = DispatchSemaphore(value: 0)
    while (try? read(name).isEmpty) != false, DispatchTime.now() < deadline {
      _ = poll.wait(timeout: .now() + .milliseconds(20))
    }
    try #require(try !read(name).isEmpty)
  }

  func attachedArguments(_ command: String) throws -> [String] {
    if command == "run" { return ["run", "--rm", "web"] }
    try #require(try invoke(["create", "web"]).status == 0)
    let record = try read("record").replacingOccurrences(
      of: #""state":"stopped""#, with: #""state":"running""#)
    try write("record", record)
    return ["exec", "web", "sh"]
  }

  func child(_ arguments: [String], environment: [String: String] = [:]) -> Process {
    let child = Process()
    child.executableURL = binary
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ].merging(environment) { _, supplied in supplied }
    return child
  }

  func invoke(
    _ arguments: [String], environment: [String: String] = [:], input: String = ""
  ) throws -> (status: Int32, output: String, error: String) {
    let child = child(arguments, environment: environment)
    try write("input", input)
    try write("stdout", "")
    try write("stderr", "")
    let stdin = try FileHandle(forReadingFrom: directory.appendingPathComponent("input"))
    let stdout = try FileHandle(forWritingTo: directory.appendingPathComponent("stdout"))
    let stderr = try FileHandle(forWritingTo: directory.appendingPathComponent("stderr"))
    defer {
      try? stdin.close()
      try? stdout.close()
      try? stderr.close()
    }
    child.standardInput = stdin
    child.standardOutput = stdout
    child.standardError = stderr
    try child.run()
    child.waitUntilExit()
    return (child.terminationStatus, try read("stdout"), try read("stderr"))
  }

  private static let backend = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    action=$1
    shift
    if [ "$action" = run ] || [ "$action" = exec ]; then
      case "${GUEST_TERMINAL:-}" in
        resize)
          exec /usr/bin/perl -e '
            $| = 1;
            $SIG{WINCH} = sub {
              my $size = pack "S4", 0, 0, 0, 0;
              ioctl(STDIN, 0x40087468, $size) or die "TIOCGWINSZ: $!";
              printf "guest size %d %d\n", unpack("S2", $size);
              exit 0;
            };
            alarm 5;
            print "resize ready\n";
            select undef, undef, undef, 6;
            exit 92;
          '
          ;;
        cancel)
          stty raw
          printf '%s' "$$" >terminal-pid
          exec /usr/bin/perl -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
            $| = 1;
            $SIG{TERM} = "IGNORE";
            my $flags = fcntl(STDIN, F_GETFL, 0) or die $!;
            fcntl(STDIN, F_SETFL, $flags | O_NONBLOCK) or die $!;
            alarm 5;
            print "cancel ready\n";
            select undef, undef, undef, 6;
            exit 93;
          '
          ;;
      esac
    fi
    if [ "${GUEST_TERMINAL:-}" = 1 ] && { [ "$action" = run ] || [ "$action" = exec ]; }; then
      [ -t 0 ] && [ -t 1 ] || exit 45
      stty opost
      /usr/bin/perl -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
        my $flags = fcntl(STDIN, F_GETFL, 0) or die $!;
        fcntl(STDIN, F_SETFL, $flags | O_NONBLOCK) or die $!;
      '
      if [ -t 2 ]; then printf '\033[?25l\033[K\r\033[?25h' >&2; fi
      printf 'guest\r\n\033[?25l\033[K\r\033[?25h\r\r\nraw\n'
      printf 'error\r' >&2
      exit 47
    fi
    case "$action" in
      list)
        if [ -f record ]; then
          printf '['
          cat record
          if [ -f extra-records ]; then cat extra-records; fi
          printf ']'
        else printf '[]'; fi
        ;;
      network|volume)
        case "$1" in
          list) printf '[]' ;;
          create) printf 'native %s create ID: %s\n' "$action" "$#" ;;
          *) exit 90 ;;
        esac
        ;;
      system)
        case "$1" in
          property) printf '{"registry":{"domain":"docker.io"}}' ;;
          status) printf '{"paths":{"appRoot":"%s"}}' "$(pwd -P)" ;;
          *) exit 90 ;;
        esac
        ;;
      image)
        if [ "$1" = pull ] || [ "$1" = push ]; then exit 0; fi
        if [ "$1" = list ]; then
          printf '[{"configuration":{"name":"docker.io/library/local:1","descriptor":{"digest":"sha256:%064d"}},"variants":[]}]' 1
          exit 0
        fi
        [ "$1" = inspect ] || exit 90
        if [ "$2" = absent:1 ]; then echo 'Error: image not found: absent:1' >&2; exit 1; fi
        printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]' 1
        ;;
      create)
        labels=
        sep=
        name=
        for arg do printf '%s\n' "$arg" >&2; done
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --name) name=$2; shift 2 ;;
            --label)
              key=$(printf '%s' "$2" | cut -d= -f1)
              val=$(printf '%s' "$2" | cut -d= -f2-)
              labels="$labels$sep\"$key\":\"$val\""; sep=,; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -p create-gate ]; then
          /usr/bin/perl -e 'alarm 5; open my $f, "<", "create-gate" or die $!; <$f>;'
        fi
        if [ -f fail-create ]; then
          if grep -q private-hostname compose.yaml; then
            printf 'invalid value private-hostname\n' >&2
          fi
          printf 'native create ID: %s\n' "$name"
          printf 'cannot create test container %s\n' "$name" >&2
          exit 27
        fi
        printf '{"id":"%s","configuration":{"creationDate":"2026-01-01T00:00:00Z","labels":{%s},"image":{"reference":"alpine:3","descriptor":{"digest":"sha256:%064d"}}},"status":{"state":"stopped"}}\n' \
          "$name" "$labels" 1 > record
        printf 'native create ID: %s\n' "$name"
        ;;
      start)
        printf 'start\n' >> calls
        sequence=$(wc -l < calls | tr -d ' ')
        state=stopped
        if [ -f held-logs ]; then
          state=running
          mkfifo "done-$sequence"
          printf '%s' "$sequence" > current
        fi
        sed -E "s/\"state\":\"stopped\"(,\"startedDate\":\"[^\"]*\")?/\"state\":\"$state\",\"startedDate\":\"2026-01-01T01:00:0$sequence""Z\"/" record > update
        mv update record
        printf 'guest output\n'
        if [ "$state" = running ]; then
          result=$(/usr/bin/perl -e 'alarm 15; open my $f, "<", $ARGV[0] or die; print scalar <$f>' "done-$sequence")
          rm -f "done-$sequence"
          if [ "$result" != end ]; then
            sed 's/"state":"running"/"state":"stopped"/' record > update
            mv update record
            exit "$result"
          fi
        fi
        ;;
      exec)
        for argument do
          if [ "$argument" = terminal-hook ]; then
            printf 'hook stdout\n'
            printf 'hook stderr\n' >&2
            exit 42
          fi
        done
        exit 91
        ;;
      run)
        printf '%s\n' "$@" > run-flags
        if [ "$(awk '$0 == "--progress" { getline; print; exit }' run-flags)" != none ]; then
          printf 'native attached run progress\n' >&2
        fi
        printf 'APP_TOKEN=guest-value\n'
        printf 'guest stderr: private-command-argument\n' >&2
        exit 31
        ;;
      build)
        printf '%s\n' "$@" > build-flags
        printf 'native build ID: routing-test:local\n'
        printf 'native build progress\n' >&2
        argument=$(awk '$0 == "--build-arg" { getline; print; exit }' build-flags)
        if [ -f echo-build-argument ]; then
          printf 'build progress for %s\n' "$argument" >&2
        fi
        if [ -f fail-build-with-argument ]; then
          printf 'build failed for %s\n' "$argument" >&2
          exit 27
        fi
        if [ -f fail-build ]; then printf 'cannot build test image\n' >&2; exit 27; fi
        ;;
      stop)
        if [ -f fail-stop ]; then printf 'cannot stop test container\n' >&2; exit 27; fi
        printf 'stop\n' >> calls
        sed 's/"state":"running"/"state":"stopped"/' record > update
        mv update record
        if [ -f current ]; then printf 'end\n' >"done-$(cat current)"; fi
        ;;
      kill)
        if [ -p concurrent-kill ]; then
          /usr/bin/perl -e '
            alarm 5;
            if ($ARGV[0] =~ /-a-1$/) {
              open my $f, ">", "concurrent-kill" or die $!;
              print $f "ready\n";
            } else {
              open my $f, "<", "concurrent-kill" or die $!;
              <$f>;
            }
          ' "$4"
        fi
        printf 'kill %s\n' "$4" >> calls
        printf '%s %s\n' "$2" "$4" >> signals
        if [ -f hold-graceful ] && [ "$2" != KILL ]; then exit 0; fi
        if [ -f held-logs ] && [ -f current ]; then
          sed 's/"state":"running"/"state":"stopped"/' record > update
          mv update record
          printf 'end\n' >"done-$(cat current)"
        fi
        ;;
      delete) rm -f record ;;
      *) exit 91 ;;
    esac
    """#
}

private final class ProgressTerminal {
  let child: Process
  private let master: FileHandle
  private let slave: FileHandle
  private let original: termios
  private let nonblockingInput: Int32
  private let jobControl: FileHandle?
  private var buffer = Data()
  private(set) var output = ""

  var progressRows: [String] {
    output.components(separatedBy: "\u{1B}[2K").dropFirst().map { segment in
      withoutProgressColor(String(segment.prefix { !$0.isNewline }))
    }
  }

  init(
    _ child: Process, stderr: FileHandle? = nil, controlling: Bool = false, columns: UInt16 = 80,
    stopBackgroundOutput: Bool = false
  ) throws {
    var masterFD: Int32 = -1
    var slaveFD: Int32 = -1
    var size = winsize(ws_row: 24, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
    try #require(openpty(&masterFD, &slaveFD, nil, nil, &size) == 0)
    master = FileHandle(fileDescriptor: masterFD, closeOnDealloc: true)
    slave = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
    var attributes = termios()
    try #require(tcgetattr(slaveFD, &attributes) == 0)
    if stopBackgroundOutput {
      attributes.c_lflag |= tcflag_t(TOSTOP)
      try #require(tcsetattr(slaveFD, TCSANOW, &attributes) == 0)
    }
    original = attributes
    let inputFlags = fcntl(slaveFD, F_GETFL)
    try #require(inputFlags != -1)
    nonblockingInput = inputFlags & O_NONBLOCK
    self.child = child
    if controlling {
      let executable = try #require(child.executableURL)
      let commands = Pipe()
      jobControl = commands.fileHandleForWriting
      child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
      child.arguments =
        ["-MPOSIX", "-MIO::Select", "-e", Self.controller, "--", executable.path]
        + (child.arguments ?? [])
      child.standardInput = commands
    } else {
      jobControl = nil
      child.standardInput = slave
    }
    child.standardOutput = slave
    child.standardError = stderr ?? slave
    try child.run()
  }

  func send(_ keys: String) throws {
    try master.write(contentsOf: Data(keys.utf8))
  }

  func jobCommand(_ command: String) throws {
    try #require(jobControl).write(contentsOf: Data((command + "\n").utf8))
  }

  func resize(rows: UInt16, columns: UInt16) throws {
    var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
    try #require(ioctl(slave.fileDescriptor, TIOCSWINSZ, &size) == 0)
  }

  func expectElapsedProgress() throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while ContinuousClock.now < deadline && child.isRunning {
      if progressRows.contains(where: { row in
        guard let time = row.split(separator: " ").last, time.last == "s",
          let seconds = Double(time.dropLast())
        else { return false }
        return seconds >= 0.2
      }) {
        return
      }
      collect()
    }
    Issue.record("The progress elapsed time did not advance: \(output)")
    throw CancellationError()
  }

  func expect(_ text: String) throws {
    let bytes = Data(text.utf8)
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while buffer.range(of: bytes) == nil && ContinuousClock.now < deadline && child.isRunning {
      collect()
    }
    let found = try #require(buffer.range(of: bytes), Comment(rawValue: output))
    buffer.removeSubrange(..<found.upperBound)
  }

  func waitForExit() throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while child.isRunning && ContinuousClock.now < deadline { collect() }
    try #require(!child.isRunning, Comment(rawValue: output))
    child.waitUntilExit()
    while collect() {}
  }

  func restored() throws -> Bool {
    var attributes = termios()
    try #require(tcgetattr(slave.fileDescriptor, &attributes) == 0)
    // Darwin sets PENDIN when reprocessing input under restored canonical settings.
    let localSettings = ~tcflag_t(PENDIN)
    let inputFlags = fcntl(slave.fileDescriptor, F_GETFL)
    try #require(inputFlags != -1)
    return nonblockingInput == inputFlags & O_NONBLOCK
      && original.c_iflag == attributes.c_iflag && original.c_oflag == attributes.c_oflag
      && original.c_cflag == attributes.c_cflag
      && original.c_lflag & localSettings == attributes.c_lflag & localSettings
      && original.c_ispeed == attributes.c_ispeed && original.c_ospeed == attributes.c_ospeed
      && withUnsafeBytes(of: original.c_cc) { Data($0) }
        == withUnsafeBytes(of: attributes.c_cc) { Data($0) }
  }

  func close() {
    if let jobControl {
      try? jobControl.close()
      while child.isRunning { collect() }
      child.waitUntilExit()
      return
    }
    if child.isRunning {
      kill(child.processIdentifier, SIGKILL)
      child.waitUntilExit()
    }
  }

  @discardableResult
  private func collect() -> Bool {
    var descriptor = pollfd(fd: master.fileDescriptor, events: Int16(POLLIN), revents: 0)
    guard poll(&descriptor, 1, 100) > 0, descriptor.revents & Int16(POLLIN) != 0 else {
      return false
    }
    var bytes = [UInt8](repeating: 0, count: 4096)
    let count = Darwin.read(master.fileDescriptor, &bytes, bytes.count)
    guard count > 0 else { return false }
    let chunk = bytes.prefix(count)
    buffer.append(contentsOf: chunk)
    output += String(decoding: chunk, as: UTF8.self)
    return true
  }

  private static let controller = #"""
    use strict;
    use warnings;
    $| = 1;
    my $session = fork // die "fork: $!";
    if ($session) { waitpid($session, 0); exit($? >> 8); }
    POSIX::setsid() >= 0 or die "setsid: $!";
    ioctl(STDOUT, 0x20007461, 0) or die "TIOCSCTTY: $!";
    $SIG{TTOU} = 'IGNORE';
    pipe(my $ready, my $start) or die "pipe: $!";
    my $job = fork // die "fork: $!";
    if (!$job) {
      close $start;
      POSIX::setpgid(0, 0) == 0 or die "setpgid: $!";
      <$ready> or die "foreground handoff failed";
      close $ready;
      $SIG{TTOU} = 'DEFAULT';
      open STDIN, '<&', \*STDOUT or die "stdin: $!";
      exec {$ARGV[0]} @ARGV or die "exec: $!";
    }
    close $ready;
    POSIX::setpgid($job, $job) == 0 or die "setpgid: $!";
    POSIX::tcsetpgrp(fileno(STDOUT), $job) == 0 or die "tcsetpgrp: $!";
    print $start "ready\n";
    close $start;
    my $commands = IO::Select->new(\*STDIN);
    my $background = 0;
    while (1) {
      if ($job && waitpid($job, POSIX::WNOHANG() | POSIX::WUNTRACED()) > 0) {
        my $status = ${^CHILD_ERROR_NATIVE};
        if (POSIX::WIFSTOPPED($status)) {
          print "job suspended\n";
        } else {
          my $code = POSIX::WIFEXITED($status) ? POSIX::WEXITSTATUS($status) : -POSIX::WTERMSIG($status);
          print "job exited $code\n";
          $job = 0;
        }
      }
      next unless $commands->can_read(0.05);
      my $command = <STDIN>;
      last unless defined $command;
      next unless $job;
      if ($command eq "suspend\n") {
        kill 'TSTP', $job or die "SIGTSTP: $!";
      } elsif ($command eq "background\n") {
        POSIX::tcsetpgrp(fileno(STDOUT), getpgrp()) == 0 or die "tcsetpgrp: $!";
        kill 'CONT', $job or die "SIGCONT: $!";
        $background = 1;
        print "job continued in background\n";
      } elsif ($command eq "foreground\n") {
        POSIX::tcflush(fileno(STDOUT), POSIX::TCIFLUSH()) == 0 or die "tcflush: $!";
        POSIX::tcsetpgrp(fileno(STDOUT), $job) == 0 or die "tcsetpgrp: $!";
        if (!$background) { kill 'CONT', $job or die "SIGCONT: $!"; }
        print "job has foreground\n";
      }
    }
    if ($job) {
      kill 'TERM', $job;
      kill 'CONT', -$job;
      for (1..10) {
        exit 0 if waitpid($job, POSIX::WNOHANG()) == $job;
        select undef, undef, undef, 0.05;
      }
      kill 'KILL', -$job;
      waitpid($job, 0);
    }
    """#
}
