import Foundation
import Testing

@testable import ComposeKit

struct ConfigFlagsTests {
  @Test func normalizesNumericResourceValuesAndRealtimeDurations() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    try """
    services:
      app:
        image: alpine
        cpu_count: 1.0
        cpu_percent: '5e1'
        cpu_quota: 25000.75
        cpu_period: 100000.0
        cpu_rt_period: 1s
        cpu_rt_runtime: 400ms
        cpu_shares: 8.9
        oom_score_adj: -1000.0
        pids_limit: 31.75
        scale: 2.0
        memswap_limit: -1
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-p", "sample", "-f", input.path, "config", "--format", "json", "-o", output.path]
    try #require(await Compose.run(args) == 0)
    let app = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))["services"]["app"]
    #expect(app["cpu_count"] == 1)
    #expect(app["cpu_percent"] == 50)
    #expect(app["cpu_quota"] == 25000)
    #expect(app["cpu_period"] == 100000)
    #expect(app["cpu_rt_period"] == 1_000_000)
    #expect(app["cpu_rt_runtime"] == 400000)
    #expect(app["cpu_shares"] == 8)
    #expect(app["oom_score_adj"] == -1000)
    #expect(app["pids_limit"] == 31)
    #expect(app["scale"] == 2)
    #expect(app["memswap_limit"] == "-1")
    try #require(await Compose.run(args + ["--no-interpolate"]) == 0)
    let raw = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))["services"]["app"]
    #expect(raw["cpu_percent"] == "5e1")
    #expect(raw["cpu_rt_runtime"] == "400ms")
  }

  @Test(arguments: [
    "cpu_count: '-1'", "cpu_percent: '-1'", "cpu_percent: '101'", "cpu_percent: '1.5'",
    "cpu_rt_runtime: '500ns'", "cpu_rt_period: '0.25'", "cpu_period: '1.5'",
    "oom_score_adj: '-1001'", "oom_score_adj: '1001'",
  ])
  func rejectsInvalidResourceNumbers(_ setting: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    try "services: {app: {image: alpine, \(setting)}}".write(
      to: input, atomically: true, encoding: .utf8)
    #expect(await Compose.run(["-p", "sample", "-f", input.path, "config", "-q"]) == 1)
  }

  @Test(arguments: [
    "mem_limit: -1", "mem_reservation: '-1'", "shm_size: -1", "build: {shm_size: -1}",
    "deploy: {resources: {limits: {memory: -1}}}",
    "deploy: {resources: {reservations: {memory: '-1'}}}",
    "pre_start: [{command: echo, mem_limit: '-1'}]",
  ])
  func rejectsNegativeMemoryBeforeRendering(_ setting: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    try "services: {app: {image: alpine, \(setting)}}".write(
      to: input, atomically: true, encoding: .utf8)
    let args = ["-p", "sample", "-f", input.path, "config", "-q"]
    #expect(await Compose.run(args) == 1)
    #expect(await Compose.run(args + ["--no-interpolate", "--no-consistency"]) == 1)
  }

  @Test func omitsEmptyDeployFieldsFromConfig() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    try """
    services:
      app:
        image: alpine
        deploy:
          mode: ""
          endpoint_mode: ""
          placement: {constraints: [], preferences: [], max_replicas_per_node: 0}
          resources:
            reservations: {devices: [], generic_resources: []}
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-p", "sample", "-f", input.path, "config", "--format", "json", "-o", output.path]
    try #require(await Compose.run(args) == 0)
    let model = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    let deploy = model["services"]["app"]["deploy"]
    #expect(deploy == ["placement": [:], "resources": ["reservations": [:]]])
  }

  @Test func defaultYAMLShowsJobNamesAndOmitsEmptyDeploymentAndWatchSettings() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.yaml")
    try """
    services:
      app:
        image: alpine
        deploy: {replicas: 2}
        develop:
          watch:
            - {action: restart, path: ./src}
            - action: sync+exec
              path: ./site
              target: /site
              exec: {command: [echo, ready]}
      worker:
        image: alpine
        deploy: {resources: {limits: {memory: 64M}}, placement: {constraints: [node.role==worker]}}
    jobs:
      cleanup:
        image: alpine
        triggers: {manual: true}
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-p", "sample", "-f", input.path, "config", "-o", output.path]
    func render(_ flags: [String]) async throws -> Value {
      try #require(await Compose.run(args + flags) == 0)
      let text = try String(contentsOf: output, encoding: .utf8)
      return try #require(ComposeYAML.parse(text).first)
    }
    let yaml = try await render([])
    #expect(yaml["jobs"]["cleanup"]["name"] == "cleanup")
    #expect(yaml["services"]["app"]["deploy"] == ["replicas": 2])
    let rules = yaml["services"]["app"]["develop"]["watch"].array
    #expect(rules.map { $0["exec"] } == [.null, ["command": ["echo", "ready"]]])
    let deploy = yaml["services"]["worker"]["deploy"]
    #expect(deploy["placement"]["constraints"] == ["node.role==worker"])
    #expect(deploy["resources"]["limits"]["memory"] == "67108864")
    let json = try await render(["--format=json"])
    #expect(json["jobs"]["cleanup"].object["name"] == nil)
    #expect(json["services"]["app"]["deploy"]["resources"] == [:])
    #expect(json["services"]["app"]["develop"]["watch"].array.first?["exec"] == ["command": .null])
    let raw = try await render(["--no-interpolate"])
    #expect(raw["jobs"]["cleanup"].object["name"] == nil)
  }

  @Test(arguments: [[], ["--compatibility"], ["--compatibility=false"]])
  func onlyExplicitCompatibilityDisablesConfigNormalization(flags: [String]) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    let envFile = directory.appendingPathComponent("compose.env")
    try "name: demo\nservices: {app: {build: .}}\n".write(
      to: input, atomically: true, encoding: .utf8)
    try "COMPOSE_COMPATIBILITY=true\n".write(to: envFile, atomically: true, encoding: .utf8)

    let arguments =
      ["-f", input.path, "--env-file", envFile.path] + flags + [
        "config", "--no-normalize=false", "--format=json", "-o", output.path,
      ]
    try #require(await Compose.run(arguments) == 0)
    let project = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    let expectedNetwork: Value = flags.contains("--compatibility") ? .null : "demo_default"
    #expect(project["networks"]["default"]["name"] == expectedNetwork)
  }

  @Test func rawConfigKeepsScalarTypesAndDoesNotResolveBuildArgsFromTheShell() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    name: demo
    services:
      app:
        image: alpine
        build:
          args: [COMPOSE_PROJECT_NAME, PRIVATE_NAME, TAG=1]
          labels: [foo=bar]
          ssh: [default]
          no_cache_filter: layer
          shm_size: 64m
        environment: [COMPOSE_PROJECT_NAME, PRIVATE_NAME]
        annotations: [one=two]
        dns_search: example.com
        expose: [8080]
        ports: [{target: 8080, published: 8000}]
        volumes: [{type: tmpfs, target: /data, tmpfs: {mode: "1777", size: 16m}}]
        gpus: all
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let project = try await ProjectLoader(
      options: Options(command: "config", flags: ["no-interpolate": []]),
      environment: ["PRIVATE_NAME": "host-value"], directory: directory
    ).load()
    let app = project.model["services"]["app"]
    #expect(app["environment"] == ["COMPOSE_PROJECT_NAME=demo", "PRIVATE_NAME"])
    #expect(app["build"]["args"] == ["COMPOSE_PROJECT_NAME=demo", "TAG=1"])
    #expect(app["build"]["labels"] == ["foo=bar"])
    #expect(app["build"]["ssh"] == ["default": .null])
    #expect(app["build"]["no_cache_filter"] == "layer")
    #expect(app["build"]["shm_size"] == "64m")
    #expect(app["annotations"] == ["one=two"])
    #expect(app["dns_search"] == "example.com")
    #expect(app["expose"] == [8080])
    #expect(app["ports"].array.first?["published"] == 8000)
    #expect(app["volumes"].array.first?["tmpfs"] == ["mode": 1023, "size": "16m"])
    #expect(app["gpus"] == [["count": "all"]])
  }

  @Test func validatesListEntriesBeforeTurningThemIntoMappings() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    let loader = ProjectLoader(
      options: Options(command: "config", flags: ["no-consistency": []]),
      environment: [:], directory: directory)
    try "services: {app: {labels: ['=value']}}".write(to: file, atomically: true, encoding: .utf8)
    #expect(try await loader.load().services["app"]?["labels"] == ["": "value"])
    try "services: {app: {environment: ['DEBUG = true']}}".write(
      to: file, atomically: true, encoding: .utf8)
    await #expect(throws: ComposeError.self) { try await loader.load() }
    try "services: {app: {environment: {'DEBUG ': ' true'}}}".write(
      to: file, atomically: true, encoding: .utf8)
    #expect(try await loader.load().services["app"]?["environment"] == ["DEBUG ": " true"])
  }

  @Test func rendersInitMountsAndBlockLimitsInBothFormats() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered")
    try """
    services:
      web:
        image: alpine
        blkio_config:
          device_read_iops: [{path: /dev/sda, rate: 120}]
          device_write_bps: [{path: /dev/sdb, rate: 2k}]
        pre_start:
          - image: busybox
            volumes:
              - ./data:/data
              - {type: bind, source: ./opt, target: /opt, bind: {create_host_path: false}}
    """.write(to: file, atomically: true, encoding: .utf8)
    let args = ["-f", file.path, "config", "-o", output.path]
    try #require(await Compose.run(args + ["--format=json"]) == 0)
    let json = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))["services"]["web"]
    #expect(json["blkio_config"]["device_read_iops"] == [["Path": "/dev/sda", "Rate": "120"]])
    #expect(json["blkio_config"]["device_write_bps"] == [["Path": "/dev/sdb", "Rate": "2048"]])
    let step = try #require(json["pre_start"].array.first)
    #expect(step["volumes"].array.map { $0["bind"] } == [[:], ["create_host_path": false]])
    try #require(await Compose.run(args) == 0)
    let yaml = try #require(ComposeYAML.parse(String(contentsOf: output, encoding: .utf8)).first)
    let web = yaml["services"]["web"]
    #expect(web["blkio_config"]["device_read_iops"] == [["path": "/dev/sda", "rate": "120"]])
    #expect(web["pre_start"].array.first?.object["command"] == nil)
  }

  @Test func watchResolvesALinkBeforeAMissingDirectoryAndRejectsDanglingLinks() async throws {
    let temp = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: temp) }
    let path = try #require(realpath(temp.path, nil))
    defer { free(path) }
    let directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    let link = directory.appendingPathComponent("link")
    let source = directory.appendingPathComponent("source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("output.json")
    try """
    services:
      app:
        image: alpine
        develop:
          watch: [{path: ./link/missing/child, action: rebuild}]
    """.write(to: input, atomically: true, encoding: .utf8)
    let arguments = ["-f", input.path, "config", "--format=json", "-o", output.path]
    try #require(await Compose.run(arguments) == 0)
    let model = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    let rule = try #require(model["services"]["app"]["develop"]["watch"].array.first)
    #expect(rule["path"].string == source.appendingPathComponent("missing/child").path)
    try FileManager.default.removeItem(at: source)
    #expect(await Compose.run(arguments) == 1)
    try #require(await Compose.run(arguments + ["--no-path-resolution"]) == 0)
    let raw = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    #expect(
      raw["services"]["app"]["develop"]["watch"].array.first?["path"] == "./link/missing/child")
  }

  @Test func watchAliasesMergeBeforeExtendsAndFileOverrides() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      base:
        image: alpine
        x-develop:
          watch: [{path: first, action: sync, target: /src, x-initialSync: true}]
      web:
        extends: base
        develop:
          watch: [{path: second, action: restart, x-initialSync: true, initial_sync: false}]
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try """
    services:
      base:
        x-develop: !reset null
      web:
        x-develop:
          watch: [{path: last, action: rebuild}]
    """.write(
      to: directory.appendingPathComponent("compose.override.yaml"), atomically: true,
      encoding: .utf8)
    let project = try await ProjectLoader(
      options: Options(command: "config", flags: ["no-path-resolution": []]),
      environment: [:], directory: directory
    ).load()
    let rules = project.model["services"]["web"]["develop"]["watch"].array
    #expect(rules.map { $0["path"] } == ["first", "second", "last"])
    #expect(rules.map { $0["initial_sync"] } == [true, .null, .null])
    #expect(project.model["services"]["web"]["x-develop"].isNull)
    #expect(project.model["services"]["base"]["develop"].isNull)
  }

  @Test func configAndRunKeepResourcesUsedOnlyByEnabledJobs() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    jobs:
      backup:
        image: alpine
        triggers: {manual: true}
        volumes: [data:/work]
        networks: [shared]
        configs: [settings]
        secrets: [auth]
        build: {context: ., secrets: [buildtoken]}
      disabled:
        image: alpine
        triggers: {manual: true}
        profiles: [other]
        volumes: [unused:/work]
    volumes: {data: {}, unused: {}}
    networks: {shared: {external: true}}
    configs: {settings: {content: value}}
    secrets: {auth: {file: auth}, buildtoken: {file: buildtoken}}
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let config = try await ProjectLoader(options: Options(command: "config"), directory: directory)
      .load()
    #expect(config.model["networks"]["shared"]["external"] == true)
    #expect(config.model["volumes"]["data"]["name"] == .string(config.name + "_data"))
    #expect(config.model["volumes"]["unused"].isNull)
    #expect(config.model["configs"]["settings"]["content"] == "value")
    #expect(Set(config.model["secrets"].object.keys) == ["auth", "buildtoken"])
    let run = try await ProjectLoader(options: Options(command: "run"), directory: directory).load(
      targets: ["backup"])
    #expect(run.model["networks"]["shared"]["external"] == true)
    #expect(run.model["volumes"]["data"]["name"] == .string(run.name + "_data"))
  }

  @Test(arguments: [
    ("services: {app: {image: alpine, profiles: [debug]}}", false),
    ("jobs: {task: {image: alpine, triggers: {manual: true}}}", true),
    ("jobs: {task: {image: alpine, profiles: [debug], triggers: {manual: true}}}", false),
  ])
  func allResourcesKeepsImplicitDefaultNetworkUsedByTheFullProject(
    _ document: String, enabled: Bool
  ) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    try ("name: demo\n" + document).write(to: input, atomically: true, encoding: .utf8)
    let arguments = ["-f", input.path, "--profile", "other"]
    let config = ["config", "--format=json", "-o", output.path]

    try #require(await Compose.run(arguments + config) == 0)
    let pruned = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    #expect(pruned["networks"]["default"]["name"] == (enabled ? "demo_default" : .null))

    try #require(await Compose.run(arguments + ["--all-resources"] + config) == 0)
    let full = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    #expect(full["services"] == [:])
    #expect(full["networks"]["default"]["name"] == "demo_default")
  }

  @Test(arguments: ["manual: true", "schedule: [\"0 0 * * *\"]"])
  func buildPrintChecksNamedVolumesOnEnabledJobs(_ trigger: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    try """
    services:
      web: {image: alpine}
    jobs:
      backup:
        image: alpine
        profiles: [maintenance]
        triggers: {\(trigger)}
        volumes: [undeclared:/work]
    """.write(to: input, atomically: true, encoding: .utf8)

    let args = ["-f", input.path, "build", "--print"]
    #expect(await Compose.run(args) == 0)
    let enabled = ["--profile", "maintenance"] + args
    #expect(await Compose.run(enabled) == 1)
    #expect(await Compose.run(enabled + ["web"]) == 1)
    let runtime = ProjectLoader(
      options: Options(command: "up", flags: ["profile": ["maintenance"]]),
      environment: [:], directory: directory)
    await #expect(throws: ComposeError.self) { try await runtime.load() }
  }

  @Test func generatedJSONLockKeepsTheBaseProjectNameAndDoesNotDuplicateInitSteps() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let base = directory.appendingPathComponent("compose.yaml")
    let lock = directory.appendingPathComponent("compose.lock.json")
    let output = directory.appendingPathComponent("resolved.json")
    let digest = "sha256:" + String(repeating: "a", count: 64)
    try """
    name: locked
    services:
      app:
        image: alpine:3.22@\(digest)
        pre_start:
          - command: [echo, hello]
    """.write(to: base, atomically: true, encoding: .utf8)
    let source = ["-f", base.path]
    try #require(
      await Compose.run(
        source + ["config", "--format=json", "--lock-image-digests", "-o", lock.path])
        == 0)
    try #require(
      await Compose.run(source + ["-f", lock.path, "config", "--format=json", "-o", output.path])
        == 0)
    let model = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
    #expect(model["name"] == "locked")
    #expect(model["services"]["app"]["image"].string == "docker.io/library/alpine@\(digest)")
    #expect(model["services"]["app"]["pre_start"].array.count == 1)
  }

  @Test func explicitBindPathsPreserveTheSamePrefixForExistingAndMissingSources() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let base = URL(
      fileURLWithPath: try #require(
        directory.withUnsafeFileSystemRepresentation {
          path -> String? in
          guard let path, let resolved = realpath(path, nil) else { return nil }
          defer { free(resolved) }
          return String(cString: resolved)
        }), isDirectory: true)
    let file = base.appendingPathComponent("compose.yaml")
    try """
    services:
      tool:
        image: alpine
        volumes: ["./:/work", "./missing:/data"]
    """.write(to: file, atomically: true, encoding: .utf8)
    let project = try await ProjectLoader(
      options: Options(command: "config", flags: ["file": [file.path]]), environment: [:]
    ).load()
    let mounts = project.model["services"]["tool"]["volumes"].array
    #expect(mounts.compactMap { $0["source"].string } == [base.path, base.path + "/missing"])
  }

  @Test func serviceHashesMatchDockerComposeForSelectedServices() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let input = fixture.directory.appendingPathComponent("compose.yaml")
    try """
    services:
      app:
        image: alpine
        command: [echo, "<a> & $$VALUE"]
        environment: {VALUE: testing, ABC: '1'}
        labels: {note: '1'}
        ports: ["127.0.0.1:8080:80"]
        volumes: [data:/www:ro]
        profiles: [dev]
        build: .
        deploy:
          replicas: 2
          resources:
            limits: {cpus: "1.0", memory: 512M}
        depends_on: [base]
        healthcheck: {test: [CMD, "true"], interval: 1s, retries: 2}
      base:
        image: alpine
      unselected:
        image: alpine
        env_file: absent.env
    volumes:
      data: {}
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-p", "sample", "--profile", "dev", "config", "--hash", "base,app,app"]
    #expect(
      try fixture.succeed(args) == """
        app d55f201926bb385e7ea92eff238c79abf91870837222f667437475e1fb9538df
        base 1401a92039735b8870d9d445faadb5d72e9aa67ac7e0da35dfd665f96546bc41

        """)
  }

  @Test func serviceHashesMatchDockerComposeForPreStartHooks() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        mask:
          image: alpine
          umask: "0027"
          pre_start: [{image: busybox, command: [echo], per_replica: true}]
        policy:
          image: alpine
          pull_policy: always
          pre_start: [{image: busybox, command: [echo], per_replica: true}]
        mixed:
          image: alpine
          user: "500:501"
          umask: "0027"
          read_only: true
          pull_policy: every_12h
          pre_start:
            - command: [echo]
              per_replica: true
            - image: busybox
              umask: "0000"
              pull_policy: always
              read_only: false
              working_dir: /tmp
      """)
    #expect(
      try fixture.succeed(["-p", "settings", "config", "--hash", "*"]) == """
        mask 573bfd74fdba3170fca9cbd0367dfc98739ee8b5564e120374e8132e759f75d1
        mixed e9a68276ca54609397aa0c213b7c51a6dfc65730eb2f89ea5719349200030de8
        policy 480e11d923427afc7a7e65fa4c48250083c04a0073e0c4dcf4b3002c3516b437

        """)
  }

  @Test func canonicalJSONKeepsProjectModelsAndOmitsNestedExtensions() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("output.json")
    try """
    name: example
    x-project: true
    services:
      app:
        image: busybox
        models: [assistant]
        x-service: example
        build:
          context: .
          x-bake: {tags: [local]}
        healthcheck: {test: [CMD, "true"], x-test: example}
    models:
      assistant:
        model: ai/smollm2
        context_size: 1024
        runtime_flags: ["--flag", "--limit=42"]
        x-model: example
      unused:
        model: ai/other
    networks:
      default:
        x-network: example
    """.write(to: input, atomically: true, encoding: .utf8)
    let options = ["-f", input.path, "config", "-o", output.path]
    #expect(await Compose.run(options + ["--format", "json"]) == 0)
    let json = try JSONDecoder().decode(Value.self, from: Data(contentsOf: output))
    #expect(
      json["models"] == [
        "assistant": [
          "model": "ai/smollm2", "context_size": 1024, "runtime_flags": ["--flag", "--limit=42"],
        ]
      ])
    #expect(json["services"]["app"]["models"] == ["assistant": .null])
    #expect(json["services"]["app"]["x-service"].isNull)
    #expect(json["services"]["app"]["build"]["x-bake"].isNull)
    #expect(json["services"]["app"]["healthcheck"]["x-test"].isNull)
    #expect(json["networks"]["default"]["x-network"].isNull)
    #expect(json["x-project"] == true)
    #expect(await Compose.run(options) == 0)
    let yaml = try #require(ComposeYAML.parse(String(contentsOf: output, encoding: .utf8)).first)
    #expect(yaml["models"]["assistant"]["model"] == "ai/smollm2")
    #expect(yaml["models"]["assistant"]["x-model"] == "example")
    #expect(yaml["services"]["app"]["x-service"] == "example")
    #expect(yaml["services"]["app"]["build"]["x-bake"]["tags"] == ["local"])
    #expect(yaml["services"]["app"]["healthcheck"]["x-test"] == "example")
    #expect(yaml["networks"]["default"]["x-network"] == "example")
  }

  @Test func rendersUninterpolatedProfilesAndUnusedResourcesWithoutConsistencyChecks() async throws
  {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    try #"""
    name: ${PROJECT_NAME:-Sample}
    services:
      app:
        image: ${IMAGE:-busybox}
        environment: [INHERITED, "VALUE=${VALUE:-fallback}"]
        env_file: missing.env
        depends_on: [missing]
      debug:
        image: busybox
        profiles: [debug]
    volumes:
      spare: {}
    """#.write(to: input, atomically: true, encoding: .utf8)
    let flags: [String: [String]] = ["no-interpolate": []]
    let project = try await ProjectLoader(
      options: Options(command: "config", flags: flags),
      environment: ["PROJECT_NAME": "host"], directory: directory
    ).load()
    #expect(project.name == "project_name-sample")
    #expect(Set(project.services.keys) == ["app", "debug"])
    #expect(project.services["app"]?["image"] == #"${IMAGE:-busybox}"#)
    #expect(project.services["app"]?["environment"] == ["INHERITED", #"VALUE=${VALUE:-fallback}"#])
    #expect(project.services["app"]?["env_file"].array.first?["required"] == true)
    #expect(project.model["volumes"]["spare"]["name"] == "project_name-sample_spare")
  }

  @Test func rebasesIncludedAndExtendedPathsWhenKeepingPathsRelative() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let nested = directory.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
    try """
    services:
      template:
        image: busybox
        build: ./build
        env_file: vars.env
        volumes: [./data:/data]
    """.write(to: nested.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try """
    include: [nested/compose.yaml]
    services:
      app:
        extends:
          service: template
          file: nested/compose.yaml
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let project = try await ProjectLoader(
      options: Options(
        command: "config", flags: ["no-path-resolution": [], "no-env-resolution": []]),
      environment: [:], directory: directory
    ).load()
    for name in ["template", "app"] {
      let service = try #require(project.services[name])
      #expect(service["build"]["context"] == "nested/build")
      #expect(service["env_file"].array.first?["path"] == "nested/vars.env")
      #expect(service["volumes"].array.first?["source"] == "nested/data")
    }
  }

  @Test func loadsModelListingsWithoutServiceEnvFilesOrPositionalServiceFiltering() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: busybox
        env_file: missing.env
        models: [alias]
      sibling:
        image: busybox
    models:
      alias:
        model: ai/smollm2
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let loader = ProjectLoader(
      options: Options(command: "config", flags: ["models": []]),
      environment: [:], directory: directory)
    let project = try await loader.load(targets: ["sibling"])
    #expect(project.model["models"]["alias"]["model"] == "ai/smollm2")
    #expect(Set(project.services.keys) == ["app", "sibling"])
  }
}
