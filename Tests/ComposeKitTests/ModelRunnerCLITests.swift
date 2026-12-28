import Foundation
import Testing

struct ModelRunnerCLITests {
  @Test func reportsModelProgressWithoutRunnerArgumentsOrEndpointValues() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let arguments = ["--progress=json", "create", "app"]
    let result = try fixture.invoke(arguments)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.isEmpty)
    let events = try result.error.split(separator: "\n").map {
      try JSONDecoder().decode([String: String].self, from: Data($0.utf8))
    }
    let actions = events.filter { $0["id"] == "model-ref" }.compactMap { $0["text"] }
    #expect(actions == ["Pulling", "Pulled", "Configuring", "Configured"])
    #expect(
      events.filter { $0["id"] == "local" }.compactMap { $0["text"] } == [
        "Configuring", "Configured",
      ])
    #expect(!result.error.contains("models.example.test"))
    #expect(!result.error.contains("--threads"))
    let quiet = try fixture.invoke(["--progress=quiet", "create", "app"])
    #expect(quiet.status == 0 && quiet.error.isEmpty)
    let preview = try fixture.invoke(["--dry-run"] + arguments)
    try #require(preview.status == 0, Comment(rawValue: preview.error))
    #expect(preview.models.isEmpty && preview.error.contains("Configuring"))
    for line in preview.error.split(separator: "\n") {
      let row = try #require(
        try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      #expect(row["dry-run"] as? Bool == true)
    }
  }

  @Test(arguments: ["pull", "configure"])
  func reportsModelPreparationFailuresBeforeCreation(_ step: String) throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["--progress=json", "create", "app"], host: ["FIXTURE_FAIL_STEP": step])
    #expect(result.status == 1 && result.output.isEmpty)
    #expect(result.models.last?.first == step)
    #expect(!result.container.contains { $0.first == "create" })
    #expect(!result.error.contains("--threads"))
    let rows = try result.error.split(separator: "\n").map {
      try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    }
    #expect(
      rows.contains { $0?["id"] as? String == "model-ref" && $0?["status"] as? String == "Error" })
  }

  @Test func preparesOnlySelectedModelsAndBindsCustomAndDefaultVariables() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["create", "app"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.models == [
        ["status", "--json"],
        ["ls", "--json"],
        ["docker-cli-plugin-metadata"],
        ["pull", "--", "ai/new-model:latest"],
        ["configure", "--context-size", "4096", "ai/new-model:latest", "--", "--threads", "3"],
        ["configure", "hf.co/Org/Existing-GGUF:Q4_K_M"],
      ])
    let envs = result.container.filter { $0.first == "create" }.map { arguments in
      zip(arguments, arguments.dropFirst()).filter { $0.0 == "--env" }.map { $0.1 }
    }
    #expect(
      envs == [
        [
          "HOSTNAME=model-fixture-dependency-1", "LOCAL_MODEL=hf.co/Org/Existing-GGUF:Q4_K_M",
          "LOCAL_URL=http://models.example.test/v1",
        ],
        [
          "CUSTOM_MODEL=ai/new-model:latest", "CUSTOM_URL=http://models.example.test/v1",
          "HOSTNAME=model-fixture-app-1",
        ],
      ])
  }

  @Test func usesReadyHostEndpointWithRunOverridesWithoutExecutingProjectHelper() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    try fixture.dotEnv(
      """
      COMPOSE_MODEL_RUNNER=\(fixture.runner.path)
      COMPOSE_MODEL_ENDPOINT=http://project.invalid
      """)
    let result = try fixture.invoke(
      ["run", "--no-deps", "-T", "--rm", "-e", "CUSTOM_MODEL=manual", "app", "true"],
      host: ["COMPOSE_MODEL_ENDPOINT": "https://ready.example.test/v1"], useRunner: false)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.models.isEmpty)
    let launch = try #require(result.container.first { $0.first == "run" })
    let name = try #require(launch.firstIndex(of: "--name"))
    #expect(launch.dropFirst(name + 1).first?.hasPrefix("model-fixture-app-run-") == true)
    #expect(launch.contains("CUSTOM_MODEL=manual"))
    #expect(launch.contains("CUSTOM_URL=https://ready.example.test/v1"))
    #expect(!launch.contains(where: { $0.hasPrefix("LOCAL_") }))
    #expect(!result.container.contains { $0.first == "create" })
  }

  @Test func treatsANullModelListingAsEmpty() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "app"], host: ["FIXTURE_MODEL_LIST": "null"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.models.contains(["pull", "--", "ai/new-model:latest"]))
    #expect(
      result.container.contains {
        $0.first == "create" && $0.contains("CUSTOM_URL=http://models.example.test/v1")
      })
  }

  @Test(arguments: ["exit", "malformed"])
  func preparesModelsWhenTheRunnerCannotListThem(failure: String) throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "app"], host: ["FIXTURE_MODEL_LIST_FAILURE": failure])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.models.contains(["ls", "--json"]))
    #expect(result.models.contains(["pull", "--", "ai/new-model:latest"]))
    #expect(
      result.models.last
        == ["configure", "--context-size", "4096", "ai/new-model:latest", "--", "--threads", "3"])
    #expect(
      result.container.contains {
        $0.first == "create" && $0.contains("CUSTOM_URL=http://models.example.test/v1")
      })
  }

  @Test func configuresAModelNamedShowWithoutSelectingTheShowSubcommand() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    try fixture.writeProject(replacingModelWith: "show")
    let result = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "app"],
      host: ["FIXTURE_MODEL_LIST": #"[{"tags":["docker.io/library/show:latest"]}]"#])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(!result.models.contains { $0.first == "pull" })
    #expect(
      result.models.last
        == [
          "configure", "--context-size", "4096", "docker.io/library/show:latest", "--", "--threads",
          "3",
        ])
    #expect(result.container.contains { $0.first == "create" && $0.contains("CUSTOM_MODEL=show") })
  }

  @Test func keepsListingsDryRunAndServicesWithoutModelsOffline() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    for arguments in [
      ["config", "--models"], ["config", "-q"], ["--dry-run", "create", "app"],
      ["create", "plain"], ["scale", "app=0", "--no-deps"],
    ] {
      let result = try fixture.invoke(arguments, host: ["COMPOSE_MODEL_RUNNER": "./docker-model"])
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(result.models.isEmpty)
      if arguments == ["config", "--models"] {
        #expect(result.output == "ai/new-model:latest\nai/unused\nhf.co/Org/Existing-GGUF:Q4_K_M\n")
        #expect(result.container.isEmpty)
      }
      if arguments.contains("--dry-run") {
        #expect(result.error.contains("[dry-run] prepare model ai/new-model:latest"))
        #expect(!result.container.contains { $0.first == "create" })
      }
    }
  }

  @Test func honorsRunnerVersionsAndExplicitGuestEndpoints() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "app"],
      host: [
        "FIXTURE_MODEL_VERSION": "v1.0.6-rc.1", "FIXTURE_MODEL_ENDPOINT": "http://localhost:12434",
        "COMPOSE_MODEL_ENDPOINT": "http://guest.example.test:12434",
      ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.models.last == ["configure", "--context-size", "4096", "ai/new-model:latest"])
    #expect(result.error.contains("1.0.6 or later"))
    #expect(
      result.container.contains { $0.contains("CUSTOM_URL=http://guest.example.test:12434") })
  }

  @Test func discoversDockerPluginAndUsesItsGuestRoutableHostEndpoint() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let config = try fixture.installDockerPlugin()
    let result = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "app"],
      host: [
        "DOCKER_CONFIG": config.path,
        "FIXTURE_MODEL_ENDPOINT": "http://model-runner.docker.internal/v1/",
        "FIXTURE_MODEL_HOST_ENDPOINT": "http://192.168.64.1:12434/v1/",
        "FIXTURE_MODEL_VERSION": "v1.2.11",
        "FIXTURE_MODEL_STATUS_STDERR": "1",
      ],
      useRunner: false)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(
      result.container.contains { $0.contains("CUSTOM_URL=http://192.168.64.1:12434/v1/") })
    #expect(
      result.models.last
        == ["configure", "--context-size", "4096", "ai/new-model:latest", "--", "--threads", "3"])
  }

  @Test func createsAnIsolatedModelNetworkWithoutStartingTheRelay() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    try fixture.writeProject(appNetwork: "bridge")
    let host = [
      "FIXTURE_MODEL_ENDPOINT": "http://model-runner.docker.internal/v1/",
      "FIXTURE_MODEL_HOST_ENDPOINT": "http://[::1]:12434/v1/a%20b/?kind=demo",
    ]
    let result = try fixture.invoke(["up", "--no-start", "--no-deps", "app"], host: host)
    try #require(result.status == 0, Comment(rawValue: result.error))
    let networks = result.container.filter { $0.starts(with: ["network", "create"]) }
    let network = try #require(networks.first?.last)
    #expect(networks.count == 1 && networks.first?.contains("--internal") == true)
    let containers = result.container.filter { $0.first == "create" }
    let app = try #require(containers.first)
    #expect(containers.count == 1 && !result.container.contains { $0.first == "start" })
    #expect(
      app.contains("CUSTOM_URL=http://model-runner.container.internal:12434/v1/a%20b/?kind=demo"))
    #expect(!app.contains { $0.contains("::1") || $0.contains(".docker.internal") })
    #expect(
      zip(app, app.dropFirst()).filter { $0.0 == "--network" }.map { $0.1 } == ["default", network])
    let cleanup = try fixture.invoke(["down"], useRunner: false, includeFile: false)
    try #require(cleanup.status == 0, Comment(rawValue: cleanup.error))
    #expect(cleanup.container.contains(["network", "delete", "--", network]))
    #expect(cleanup.models.isEmpty)
  }

  @Test func rejectsAmbiguousLoopbackEndpointsBeforePreparingModels() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    try fixture.writeProject(appNetwork: "bridge")
    for address in [
      "http://localhost/exp/vDD4.40/v1/", "https://127.0.0.1:12434/",
      "http://0.0.0.0:12434", "http://[::]:12434", "http://unknown.localhost:12434",
    ] {
      let result = try fixture.invoke(
        ["up", "--no-start", "--no-deps", "app"], host: ["FIXTURE_MODEL_ENDPOINT": address])
      #expect(
        result.status == 1 && result.error.contains("COMPOSE_MODEL_ENDPOINT"),
        Comment(rawValue: result.error))
      #expect(result.models == [["status", "--json"]])
      #expect(!result.container.contains { $0.contains("create") })
    }
  }

  @Test func discoversModelRunnerInDockerConfigExtraDirectoriesAndPreservesBareReferences() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let config = fixture.directory.appendingPathComponent("docker")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
    try JSONEncoder().encode(["cliPluginsExtraDirs": [fixture.directory.path]])
      .write(to: config.appendingPathComponent("config.json"))
    try fixture.writeProject(replacingModelWith: "host-unique-model")
    let result = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "app"],
      host: [
        "DOCKER_CONFIG": config.path, "DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND": "docker",
      ], useRunner: false)
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.models.contains(["pull", "--", "host-unique-model"]))
    #expect(
      result.models.last
        == ["configure", "--context-size", "4096", "host-unique-model", "--", "--threads", "3"])
    #expect(result.container.contains { $0.contains("CUSTOM_MODEL=host-unique-model") })
  }

  @Test func reportsUnavailableRunnerBeforePullingOrCreatingAnything() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let stopped = try fixture.invoke(
      ["create", "app"],
      host: ["FIXTURE_MODEL_RUNNING": "false", "FIXTURE_MODEL_ENDPOINT": ""])
    #expect(stopped.status != 0 && stopped.error.contains("Docker Model Runner is stopped"))
    #expect(stopped.models == [["status", "--json"]])
    #expect(!stopped.container.contains { $0.first == "create" })

    for host in ["model-runner.docker.internal.", "localhost", "127.2.3.4", "[::ffff:127.0.0.1]"] {
      let unreachable = try fixture.invoke(
        ["run", "--no-deps", "-T", "app", "true"],
        host: ["FIXTURE_MODEL_ENDPOINT": "http://\(host):12434/v1/"])
      #expect(unreachable.status != 0 && unreachable.error.contains("COMPOSE_MODEL_ENDPOINT"))
      #expect(unreachable.models == [["status", "--json"]])
      #expect(!unreachable.container.contains { $0.first == "run" })
    }
  }

  @Test func recreatesServicesWithChangedEndpointsAndLeavesOtherServicesAlone() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }

    for (index, host) in ["first.example.test", "first.example.test", "second.example.test"]
      .enumerated()
    {
      let endpoint = "http://\(host)/v1/"
      let result = try fixture.invoke(
        ["up", "--no-start", "--no-deps", "app", "plain"],
        host: ["COMPOSE_MODEL_ENDPOINT": endpoint], useRunner: false)
      try #require(result.status == 0, Comment(rawValue: result.error))
      let changed = result.container.filter { $0.first == "delete" || $0.first == "create" }
      if index == 0 {
        #expect(
          changed.map { Array($0.prefix(3)) } == [
            ["create", "--name", "model-fixture-app-1"],
            ["create", "--name", "model-fixture-plain-1"],
          ])
        #expect(changed.first?.contains("CUSTOM_URL=\(endpoint)") == true)
      } else if index == 1 {
        #expect(changed.isEmpty)
      } else {
        #expect(
          changed.map { Array($0.prefix(3)) } == [
            ["delete", "--", "model-fixture-app-1"], ["create", "--name", "model-fixture-app-1"],
          ])
        #expect(changed.last?.contains("CUSTOM_URL=\(endpoint)") == true)
      }
      #expect(result.models.isEmpty)
    }

    let same = try fixture.invoke(
      ["up", "--no-start", "--no-deps", "--no-recreate", "app"],
      host: ["COMPOSE_MODEL_ENDPOINT": "http://third.example.test/v1/"], useRunner: false)
    try #require(same.status == 0, Comment(rawValue: same.error))
    #expect(!same.container.contains { $0.first == "create" || $0.first == "delete" })

    for command in ["start", "restart"] {
      let result = try fixture.invoke(
        [command, "app"], host: ["FIXTURE_MODEL_ENDPOINT": "http://third.example.test/v1/"])
      #expect(
        result.status != 0 && result.error.contains("Run up to reconcile"),
        Comment(rawValue: result.error))
      #expect(result.models == [["status", "--json"]])
      #expect(
        result.container.compactMap(\.first).allSatisfy {
          !["create", "delete", "start", "stop"].contains($0)
        })
    }
    let inventoryStart = try fixture.invoke(
      ["start", "app"], host: ["COMPOSE_MODEL_ENDPOINT": "http://third.example.test/v1/"],
      useRunner: false, includeFile: false)
    #expect(
      inventoryStart.status != 0 && inventoryStart.error.contains("Run up to reconcile"),
      Comment(rawValue: inventoryStart.error))
  }

  @Test func rejectsAnUnsafeModelOrRunnerBeforeExecutingIt() throws {
    let fixture = try ModelRunnerFixture()
    defer { fixture.remove() }
    let relative = try fixture.invoke(
      ["create", "app"], host: ["COMPOSE_MODEL_RUNNER": "./docker-model"])
    #expect(relative.status != 0 && relative.error.contains("absolute path"))
    #expect(relative.models.isEmpty)

    for endpoint in ["http://example.test:65536/v1", "http://user:secret@example.test/v1"] {
      let invalid = try fixture.invoke(
        ["create", "app"], host: ["COMPOSE_MODEL_ENDPOINT": endpoint])
      #expect(invalid.status != 0 && invalid.error.contains("absolute HTTP or HTTPS"))
      #expect(invalid.models.isEmpty)
    }

    try fixture.writeProject(replacingModelWith: "--help")
    let badReference = try fixture.invoke(["create", "app"])
    #expect(badReference.status != 0 && badReference.error.contains("valid model reference"))
    #expect(badReference.models.isEmpty)
    #expect(!badReference.container.contains { $0.first == "create" })
  }
}

private struct ModelRunnerFixture {
  let directory: URL
  let runner: URL
  private let executable: URL

  init() throws {
    executable = try composeExecutable()
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    runner = directory.appendingPathComponent("docker-model")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    try writeExecutable(Self.modelScript, to: runner)
    try writeExecutable(Self.containerScript, to: directory.appendingPathComponent("container"))
    try writeProject()
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func dotEnv(_ contents: String) throws {
    try contents.write(
      to: directory.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
  }

  func installDockerPlugin() throws -> URL {
    let config = directory.appendingPathComponent("docker")
    let plugins = config.appendingPathComponent("cli-plugins")
    try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: runner, to: plugins.appendingPathComponent("docker-model"))
    return config
  }

  func writeProject(
    replacingModelWith reference: String = "ai/new-model:latest", appNetwork: String = "none"
  ) throws {
    try """
    services:
      app:
        image: busybox:1
        network_mode: \(appNetwork)
        depends_on: [dependency]
        environment:
          CUSTOM_MODEL: from-service
        models:
          model-ref:
            model_var: CUSTOM_MODEL
            endpoint_var: CUSTOM_URL
      dependency:
        image: busybox:1
        network_mode: none
        models: [local]
      idle:
        image: busybox:1
        network_mode: none
        models: [unused]
      plain:
        image: busybox:1
        network_mode: none
    models:
      model-ref:
        model: \(reference)
        context_size: 4096
        runtime_flags: ["--threads", "3"]
      local:
        model: hf.co/Org/Existing-GGUF:Q4_K_M
      unused:
        model: ai/unused
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
  }

  func invoke(
    _ arguments: [String], host: [String: String] = [:], useRunner: Bool = true,
    includeFile: Bool = true
  ) throws -> (
    status: Int32, output: String, error: String, models: [[String]], container: [[String]]
  ) {
    let modelLog = directory.appendingPathComponent("model.log")
    let containerLog = directory.appendingPathComponent("container.log")
    let errorLog = directory.appendingPathComponent("error.log")
    for file in [modelLog, containerLog, errorLog] { try Data().write(to: file) }
    let records = directory.appendingPathComponent("records")
    try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
    let errors = try FileHandle(forWritingTo: errorLog)
    defer { try? errors.close() }
    let output = Pipe()
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = directory
    child.arguments =
      ["-p", "model-fixture"] + (includeFile ? ["-f", "compose.yaml"] : []) + arguments
    var environment = [
      "HOME": directory.path,
      "CFFIXED_USER_HOME": directory.path,
      "DOCKER_HOST": "unix://\(directory.path)/missing.sock",
      "PATH": "\(directory.path):/usr/bin:/bin",
      "FIXTURE_MODEL_LOG": modelLog.path,
      "FIXTURE_CONTAINER_LOG": containerLog.path,
      "FIXTURE_CONTAINER_RECORDS": records.path,
    ]
    if useRunner { environment["COMPOSE_MODEL_RUNNER"] = runner.path }
    child.environment = environment.merging(host) { _, explicit in explicit }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = errors
    try child.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (
      child.terminationStatus, String(decoding: data, as: UTF8.self),
      try String(contentsOf: errorLog, encoding: .utf8), try calls(in: modelLog),
      try calls(in: containerLog)
    )
  }

  private func calls(in log: URL) throws -> [[String]] {
    try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
      $0.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
    }
  }

  private func writeExecutable(_ contents: String, to file: URL) throws {
    try Data(contents.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
  }

  private static let modelScript = #"""
    #!/bin/sh
    set -eu
    [ "$PWD" = / ]
    [ -z "${DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND:-}" ]
    printf '%s\0' "$@" >> "$FIXTURE_MODEL_LOG"
    printf '\n' >> "$FIXTURE_MODEL_LOG"
    if [ "$1" = "${FIXTURE_FAIL_STEP:-}" ]; then
      printf 'failed to process %s\n' "$*" >&2
      exit 13
    fi
    case "$1" in
      status)
        if [ "${FIXTURE_MODEL_STATUS_STDERR:-}" = 1 ]; then exec >&2; fi
        printf '{"running":%s,"endpoint":"%s","endpointHost":"%s"}\n' \
          "${FIXTURE_MODEL_RUNNING:-true}" "${FIXTURE_MODEL_ENDPOINT-http://models.example.test/v1}" \
          "${FIXTURE_MODEL_HOST_ENDPOINT:-}"
        ;;
      ls)
        case "${FIXTURE_MODEL_LIST_FAILURE:-}" in
          exit) printf '%s\n' 'listing unavailable' >&2; exit 17 ;;
          malformed) printf '%s\n' 'not JSON'; exit 0 ;;
        esac
        if [ -n "${FIXTURE_MODEL_LIST:-}" ]; then
          printf '%s\n' "$FIXTURE_MODEL_LIST"
        else
          printf '%s\n' '[{"tags":["huggingface.co/org/existing-gguf:Q4_K_M"]}]'
        fi
        ;;
      docker-cli-plugin-metadata) printf '{"Version":"%s"}\n' "${FIXTURE_MODEL_VERSION:-v1.0.6}" ;;
      pull) ;;
      configure)
        shift
        if [ "${1:-}" = --context-size ]; then shift 2; fi
        if [ "${1:-}" = show ]; then
          printf 'configure selected the show subcommand\n' >&2
          exit 12
        fi
        ;;
      *) exit 9 ;;
    esac
    """#

  private static let containerScript = #"""
    #!/bin/sh
    set -eu
    /usr/bin/perl -e '
      my $call = join("\0", @ARGV, "\n");
      syswrite(STDOUT, $call) == length($call) or die "record container call: $!";
    ' -- "$@" >> "$FIXTURE_CONTAINER_LOG"
    case "$1 ${2:-}" in
      'list --all')
        printf '['
        separator=
        for record in "$FIXTURE_CONTAINER_RECORDS"/*.json; do
          [ -f "$record" ] || continue
          printf '%s' "$separator"
          cat "$record"
          separator=,
        done
        printf ']\n'
        ;;
      'image inspect')
        printf '%s\n' '[{"configuration":{"descriptor":{"digest":"sha256:fixture"}},"variants":[]}]' ;;
      'network list')
        if [ -f network.json ]; then cat network.json; else echo '[]'; fi ;;
      'network create')
        printf '[{"id":"%s","configuration":{"mode":"hostOnly","labels":{"%s":"%s"}}}]\n' \
          "$6" "${5%%=*}" "${5#*=}" > network.json ;;
      'network delete') rm network.json ;;
      'create --name')
        name=$3
        shift 3
        labels= separator=
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --label)
              labels="$labels$separator\"${2%%=*}\":\"${2#*=}\""
              separator=,
              shift 2 ;;
            *) shift ;;
          esac
        done
        printf '{"id":"%s","configuration":{"labels":{%s},"image":{"descriptor":{"digest":"sha256:fixture"}}},"status":{"state":"stopped"}}\n' \
          "$name" "$labels" > "$FIXTURE_CONTAINER_RECORDS/$name.json"
        ;;
      'delete --') rm "$FIXTURE_CONTAINER_RECORDS/$3.json" ;;
      'run '*) ;;
      *) exit 9 ;;
    esac
    """#
}
