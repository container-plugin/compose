import Foundation
import Testing

@testable import ComposeKit

struct ProjectTests {
  @Test func explicitNetworkModeDoesNotDeclareTheDefaultNetwork() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("compose.yaml")
    let workload = #"app: {image: alpine, network_mode: "", networks: [default]}"#
    let loader = ProjectLoader(
      options: Options(command: "config"), environment: [:], directory: root)
    try "services: {\(workload)}".write(to: file, atomically: true, encoding: .utf8)
    await #expect(throws: ComposeError.self) { try await loader.load() }
    for document in [
      "services: {\(workload)}\nnetworks: {default: {}}",
      "services: {\(workload), peer: {image: alpine}}",
    ] {
      try document.write(to: file, atomically: true, encoding: .utf8)
      let project = try await loader.load()
      #expect(project.model["networks"]["default"]["name"] == .string(project.name + "_default"))
    }
  }

  @Test func importsIncludesBeforeExtendsAndFileOverrides() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let component = root.appendingPathComponent("component")
    try FileManager.default.createDirectory(at: component, withIntermediateDirectories: true)
    try """
    services:
      app:
        image: alpine
        environment: [CLEAR=yes, MODE=child, INCLUDED=yes]
      template:
        image: alpine:3
    """.write(
      to: component.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try """
    include: [component/compose.yaml]
    services:
      app:
        environment: {MODE: local}
      derived:
        extends: template
    """.write(to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try """
    services:
      app:
        environment: {CLEAR: !reset null, OVERRIDE: yes}
    """.write(to: root.appendingPathComponent("override.yaml"), atomically: true, encoding: .utf8)

    let loader = ProjectLoader(
      options: Options(command: "config", flags: ["file": ["compose.yaml", "override.yaml"]]),
      environment: [:], directory: root)
    let project = try await loader.load()
    #expect(project.services["app"]?["image"] == "alpine")
    #expect(
      project.services["app"]?["environment"]
        == ["MODE": "local", "INCLUDED": "yes", "OVERRIDE": "yes"])
    #expect(project.services["derived"]?["image"] == "alpine:3")

    try "services: {other: {extends: template}}".write(
      to: root.appendingPathComponent("override.yaml"), atomically: true, encoding: .utf8)
    await #expect(throws: ComposeError.self) { try await loader.load() }
  }

  @Test func includeOverridesResetEarlierKeysAndUseTheDeclaringEnvironment() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let component = root.appendingPathComponent("component")
    try FileManager.default.createDirectory(at: component, withIntermediateDirectories: true)
    try """
    services:
      app: {image: alpine, environment: [CLEAR=included, LOCAL], env_file: values.env}
    """.write(
      to: component.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try "LOCAL=child".write(
      to: component.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try "FROM_FILE=${LOCAL}".write(
      to: component.appendingPathComponent("values.env"), atomically: true, encoding: .utf8)
    let input = root.appendingPathComponent("compose.yaml")
    try "services: {app: {image: alpine, environment: [KEEP=yes, CLEAR=base]}}".write(
      to: input, atomically: true, encoding: .utf8)
    try """
    include: !override [component/compose.yaml]
    services:
      app:
        environment: {CLEAR: !reset null, LOCAL: null}
        extends: !reset null
    """.write(to: root.appendingPathComponent("override.yaml"), atomically: true, encoding: .utf8)
    let loader = ProjectLoader(
      options: Options(command: "config", flags: ["file": ["compose.yaml", "override.yaml"]]),
      environment: [:], directory: root)
    let project = try await loader.load()
    #expect(
      project.services["app"]?["environment"] == ["KEEP": "yes", "LOCAL": .null, "FROM_FILE": ""])
  }

  @Test func validatesEachComposeFileBeforeApplyingLaterResets() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try "services: {app: {image: alpine, bad_property: value}}".write(
      to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try "services: {app: {bad_property: !reset null}}".write(
      to: root.appendingPathComponent("override.yaml"), atomically: true, encoding: .utf8)
    let loader = ProjectLoader(
      options: Options(command: "config", flags: ["file": ["compose.yaml", "override.yaml"]]),
      environment: [:], directory: root)
    await #expect(throws: ComposeError.self) { try await loader.load() }
  }

  @Test func extendsRebasesBuildAndWatchPathsFromTheParentFile() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let component = root.appendingPathComponent("component")
    try FileManager.default.createDirectory(at: component, withIntermediateDirectories: true)
    try """
    services:
      template:
        build:
          context: ./src
          additional_contexts: [assets=./assets, image=docker-image://alpine]
          ssh: [default, key=./agent]
          dockerfile: Role.Dockerfile
        develop:
          watch: [{action: rebuild, path: ./watched}]
      unrelated:
        extends: missing
    """.write(
      to: component.appendingPathComponent("template.yaml"), atomically: true, encoding: .utf8)
    try "services: {app: {extends: {file: component/template.yaml, service: template}}}".write(
      to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    for relative in [false, true] {
      let flags = relative ? ["no-path-resolution": [String]()] : [:]
      let project = try await ProjectLoader(
        options: Options(command: "config", flags: flags), environment: [:], directory: root
      ).load()
      let app = try #require(project.services["app"])
      let prefix = relative ? "component" : component.path
      #expect(app["build"]["context"] == .string(prefix + "/src"))
      #expect(app["build"]["additional_contexts"]["assets"] == .string(prefix + "/assets"))
      #expect(app["build"]["additional_contexts"]["image"] == "docker-image://alpine")
      #expect(app["build"]["ssh"] == ["default", .string("key=" + prefix + "/agent")])
      #expect(app["build"]["dockerfile"] == "Role.Dockerfile")
      let watchPath = try #require(app["develop"]["watch"].array.first?["path"].string)
      if relative {
        #expect(watchPath == "component/watched")
      } else {
        let watch = URL(fileURLWithPath: watchPath)
        let files = FileManager.default
        #expect(watchPath.hasPrefix("/") && watch.lastPathComponent == "watched")
        let actual = try files.attributesOfItem(atPath: watch.deletingLastPathComponent().path)
        let expected = try files.attributesOfItem(atPath: component.path)
        #expect(actual[.systemFileNumber] as? NSNumber == expected[.systemFileNumber] as? NSNumber)
      }
    }
  }

  @Test func configOfExplicitProfileServiceSkipsUnselectedProfileSiblings() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try """
    services:
      stable: {image: alpine}
      app:
        image: alpine
        profiles: [debug]
        depends_on: [db]
      db: {image: alpine, profiles: [debug]}
      invalid: {image: alpine, profiles: [debug], depends_on: [missing]}
      unreadable: {image: alpine, profiles: [debug], env_file: does-not-exist.env}
    """.write(to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let loader = ProjectLoader(
      options: Options(command: "config"), environment: [:], directory: root)
    let project = try await loader.load(targets: ["app"])
    #expect(Set(project.services.keys) == ["app", "db"])
    await #expect(throws: ComposeError.self) { try await loader.load(targets: ["invalid"]) }
    await #expect(throws: ComposeError.self) { try await loader.load(targets: ["unreadable"]) }
  }

  @Test func usesTaggedProjectNamesAndFillsDeployReplicasFromScale() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try """
    name: original
    services:
      app:
        image: alpine
        scale: 2
        deploy: {labels: {app: example}}
        environment: [COMPOSE_PROJECT_NAME]
    """.write(to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let overlay = root.appendingPathComponent("override.yaml")
    let loader = ProjectLoader(
      options: Options(command: "config", flags: ["file": ["compose.yaml", "override.yaml"]]),
      environment: [:], directory: root)
    for (directive, expected) in [
      ("!override replacement", "replacement"), ("!reset null", "null"),
    ] {
      try "name: \(directive)".write(to: overlay, atomically: true, encoding: .utf8)
      let project = try await loader.load()
      let app = try #require(project.services["app"])
      #expect(project.name == expected)
      #expect(app["environment"]["COMPOSE_PROJECT_NAME"] == .string(expected))
      #expect(app["deploy"]["replicas"] == 2)
    }
  }

  @Test func resolvesLocalVolumeDevicesInTheDeclaringProject() async throws {
    let root = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let nested = root.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try """
    include: [nested/compose.yaml]
    services:
      app:
        image: alpine
        volumes: [localdata:/data, implicit:/implicit, other:/other, compound:/compound]
    volumes:
      localdata: {driver: local, driver_opts: {type: none, o: bind, device: ./data}}
      implicit: {driver_opts: {type: none, o: bind, device: ./implicit}}
      other: {driver: other, driver_opts: {o: bind, device: ./other}}
      compound: {driver: local, driver_opts: {o: 'bind,ro', device: ./compound}}
    """.write(to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try """
    services:
      child: {image: alpine, volumes: [shared:/shared]}
    volumes:
      shared: {driver: local, driver_opts: {type: none, o: bind, device: ./shared}}
    """.write(to: nested.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    for mode in ["", "no-normalize", "no-interpolate", "no-path-resolution"] {
      let options = Options(command: "config", flags: mode.isEmpty ? [:] : [mode: []])
      let project = try await ProjectLoader(options: options, environment: [:], directory: root)
        .load()
      let volumes = project.model["volumes"]
      let relative = mode == "no-path-resolution"
      #expect(
        volumes["localdata"]["driver_opts"]["device"].string
          == (relative ? "./data" : root.path + "/data"))
      #expect(
        volumes["shared"]["driver_opts"]["device"].string
          == (relative ? "nested/shared" : nested.path + "/shared"))
      for name in ["implicit", "other", "compound"] {
        #expect(volumes[name]["driver_opts"]["device"].string == "./" + name)
      }
    }
  }

  @Test func validatesBuildContextsAndNetworkReferencesWithActiveProfiles() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    try """
    services:
      app:
        build:
          context: ~/code
          additional_contexts: {base: service:base}
      base:
        profiles: [dev]
        build:
          context: .
          additional_contexts: {missing: service:missing}
    """.write(to: file, atomically: true, encoding: .utf8)
    let loader = ProjectLoader(
      options: Options(command: "config"), environment: ["HOME": "/tmp/compose-user"],
      directory: directory)
    let model = try await loader.load().model
    #expect(model["services"]["app"]["build"]["context"] == "/tmp/compose-user/code")
    await #expect(throws: ComposeError.self) { try await loader.load(targets: ["base"]) }
    let dev = ProjectLoader(
      options: Options(command: "config", flags: ["profile": ["dev"]]),
      environment: [:], directory: directory)
    await #expect(throws: ComposeError.self) { try await dev.load(targets: ["base"]) }
    try """
    services:
      app:
        image: busybox
        network_mode: service:db
        depends_on:
          db: {condition: service_started, required: false}
      db:
        profiles: [db]
        image: alpine
    """.write(to: file, atomically: true, encoding: .utf8)
    await #expect(throws: ComposeError.self) { try await loader.load() }
    #expect(try await loader.load(targets: ["db"]).services["db"]?["image"] == "alpine")
    let active = ProjectLoader(
      options: Options(command: "config", flags: ["profile": ["db"]]),
      environment: [:], directory: directory)
    #expect(try await active.load(targets: ["db"]).services["db"]?["image"] == "alpine")
  }

  @Test(arguments: ["-2", "101", "1k", "\"2g\""])
  func validatesSwappinessOnJobsServicesAndInitSteps(_ value: String) async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    for model in [
      "jobs: {job: {image: alpine, triggers: {manual: true}, mem_swappiness: \(value)}}",
      "services: {web: {image: alpine, mem_swappiness: \(value)}}",
      "services: {web: {image: alpine, pre_start: [{image: init, mem_swappiness: \(value)}]}}",
    ] {
      try model.write(to: file, atomically: true, encoding: .utf8)
      let loader = ProjectLoader(
        options: Options(command: "config"), environment: [:], directory: directory)
      await #expect(throws: ComposeError.self) { try await loader.load() }
    }
  }

  @Test func includesUseTheirOwnResourceValuesWithoutPrintingSecrets() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("output.json")
    try """
    name: scoped
    include:
      - path: first.yaml
        env_file: first.env
      - path: second.yaml
        env_file: second.env
    """.write(to: input, atomically: true, encoding: .utf8)
    for name in ["first", "second"] {
      try """
      services:
        \(name):
          image: alpine
          network_mode: none
          secrets: [\(name)]
          configs: [\(name)]
      secrets:
        \(name): {environment: COMPOSE_SCOPE_TEST_TOKEN}
      configs:
        \(name): {environment: COMPOSE_SCOPE_TEST_CONFIG}
      """.write(
        to: directory.appendingPathComponent("\(name).yaml"), atomically: true, encoding: .utf8)
      try "COMPOSE_SCOPE_TEST_TOKEN=\(name)-private\nCOMPOSE_SCOPE_TEST_CONFIG=\(name)-config\n"
        .write(
          to: directory.appendingPathComponent("\(name).env"), atomically: true, encoding: .utf8)
    }
    for flags in [[], ["--no-interpolate"]] {
      #expect(
        await Compose.run(
          ["-f", input.path, "config", "-o", output.path, "--format", "json"] + flags)
          == 0)
      let rendered = try String(contentsOf: output, encoding: .utf8)
      #expect(!rendered.contains("-private"))
      #expect(rendered.contains("COMPOSE_SCOPE_TEST_TOKEN"))
    }
    let options = Options(command: "up")
    let loader = ProjectLoader(options: options, environment: [:], directory: directory)
    let project = try await loader.load()
    let engine = Engine(project: project, options: options, cli: AppleCLI(dryRun: true))
    for name in ["first", "second"] {
      let launch = try engine.containerLaunch(service: name, index: 1, name: "scoped-\(name)-1")
      let mounted = launch.files.filter { file in
        launch.arguments.contains { $0.contains(file.location.path) }
      }
      #expect(
        Set(mounted.map(\.contents))
          == Set([
            Data("\(name)-private".utf8), Data("\(name)-config".utf8),
          ]))
      #expect(!launch.arguments.contains(where: { $0.contains("-private") }))
    }
    try "COMPOSE_SCOPE_TEST_TOKEN=rotated\nCOMPOSE_SCOPE_TEST_CONFIG=first-config\n".write(
      to: directory.appendingPathComponent("first.env"), atomically: true, encoding: .utf8)
    let updated = try await loader.load()
    #expect(try updated.serviceHash("first") != project.serviceHash("first"))
    #expect(try updated.serviceHash("second") == project.serviceHash("second"))

    try "secrets: {first: {environment: UNSET_COMPOSE_SCOPE_TEST_TOKEN}}".write(
      to: directory.appendingPathComponent("compose.override.yaml"), atomically: true,
      encoding: .utf8)
    let overridden = try await loader.load()
    #expect(overridden.resourceValue("secrets", "first") == nil)
    #expect(overridden.resourceValue("secrets", "second") == "second-private")
  }

  @Test func invalidProjectFixturesFailAtTheConfigurationBoundary() async throws {
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Fixtures/Comparison/rejected")
    let fixtures = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil
    )
    .filter { $0.pathExtension == "yaml" }
    try #require(!fixtures.isEmpty)
    for input in fixtures {
      let loader = ProjectLoader(
        options: Options(command: "config", flags: ["file": [input.path]]),
        environment: [:], directory: directory)
      await #expect(throws: ComposeError.self, Comment(rawValue: input.lastPathComponent)) {
        try await loader.load()
      }
    }
  }

  @Test func ordersOnlySelectedDependenciesOnce() throws {
    let project = Project(
      name: "demo", directory: .temporaryDirectory, files: [],
      model: [
        "services": [
          "web": ["depends_on": ["db": [:], "cache": ["required": false]]],
          "worker": ["depends_on": ["db": [:]]],
          "db": ["image": "postgres"],
          "other": ["image": "alpine"],
        ]
      ])
    #expect(try project.order(["web", "worker"]) == ["db", "web", "worker"])
    #expect(try project.order(["web"], dependencies: .none) == ["web"])
    #expect(throws: ComposeError.self) { try project.order(["missing"]) }
  }

  @Test func detectsCyclesAndUndefinedServices() {
    for target in ["a", "missing"] {
      let project = Project(
        name: "demo", directory: .temporaryDirectory, files: [],
        model: [
          "services": ["a": ["depends_on": .object([target: [:]])]]
        ])
      #expect(throws: ComposeError.self) { try project.order([]) }
    }
  }

  @Test func validatesModelsBeforeConfigSelectionAndRetainsRuntimeModelReferences() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    let services = """
      services:
        inference:
          image: busybox
          models: [inference]
        web:
          image: busybox
      """
    let config = ProjectLoader(
      options: Options(command: "config"), environment: [:], directory: directory)
    try services.write(to: file, atomically: true, encoding: .utf8)
    await #expect(throws: ComposeError.self) { try await config.load(targets: ["web"]) }
    let unchecked = ProjectLoader(
      options: Options(command: "config", flags: ["no-consistency": []]),
      environment: [:], directory: directory)
    #expect(try await unchecked.load().services["inference"]?["models"] == ["inference": .null])
    try (services + "\nmodels:\n  inference:\n    model: ai/smollm2\n").write(
      to: file, atomically: true, encoding: .utf8)
    let runtime = ProjectLoader(
      options: Options(command: "up"), environment: [:], directory: directory)
    #expect(try await runtime.load().model["models"]["inference"]["model"] == "ai/smollm2")
    #expect(try await config.load(targets: ["web"]).model["models"].isNull)
  }

  @Test func resolvesEnvironmentOnlyForEnabledProfiles() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      web:
        image: busybox
      diagnostic:
        image: busybox
        profiles: [debug]
        env_file: missing.env
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let loader = ProjectLoader(
      options: Options(command: "config"), environment: [:], directory: directory)
    #expect(try await loader.load().profiles == ["debug"])
    #expect(try await loader.load().services.keys.sorted() == ["web"])
    await #expect(throws: ComposeError.self) { try await loader.load(targets: ["diagnostic"]) }
  }

  @Test func loadsDefaultEnvironmentBesideAnExplicitComposeFile() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let nested = directory.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
    try "TAG=cwd\n".write(
      to: directory.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try "TAG=file\n".write(
      to: nested.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try #"""
    services:
      web:
        image: busybox:${TAG}
    """#.write(
      to: nested.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let project = try await ProjectLoader(
      options: Options(command: "config", flags: ["file": ["project/compose.yaml"]]),
      environment: [:], directory: directory
    ).load()
    #expect(project.services["web"]?["image"] == "busybox:file")
    #expect(project.directory.path == nested.path)
  }

  @Test func usesTheInvocationDirectoryForMissingPWDInProjectInterpolation() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let projectDirectory = directory.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(
      at: projectDirectory, withIntermediateDirectories: false)
    try "PWD=ignored\nFROM_DOTENV=${PWD}\n".write(
      to: projectDirectory.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    try #"""
    services:
      app:
        image: alpine
        environment:
          DIRECT: ${PWD}
          FROM_DOTENV: ${FROM_DOTENV}
    """#.write(
      to: projectDirectory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8
    )
    for pwd in [nil, "", "/explicit"] as [String?] {
      let environment = pwd.map { ["PWD": $0] } ?? [:]
      let options = Options(command: "config", flags: ["project-directory": ["project"]])
      let project = try await ProjectLoader(
        options: options, environment: environment, directory: directory
      ).load()
      let expected = Value.string(pwd ?? directory.path)
      #expect(
        project.services["app"]?["environment"] == ["DIRECT": expected, "FROM_DOTENV": expected])
    }
  }

  @Test func explicitProjectNameUsesInventoryForExistingContainers() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try "services: invalid".write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    let flags = ["project-name": ["demo"]]
    for command in ["ps", "exec", "logs", "down", "port"] {
      let loader = ProjectLoader(
        options: Options(command: command, flags: flags), environment: [:], directory: directory)
      let project = try await loader.load(targets: ["web"])
      #expect(project.name == "demo")
      #expect(project.files.isEmpty)
    }
    for command in ["config", "up"] {
      let loader = ProjectLoader(
        options: Options(command: command, flags: flags), environment: [:], directory: directory)
      await #expect(throws: ComposeError.self) { try await loader.load() }
    }
    let explicit = ProjectLoader(
      options: Options(command: "ps", flags: ["project-name": ["demo"], "file": ["compose.yaml"]]),
      environment: [:], directory: directory)
    await #expect(throws: ComposeError.self) { try await explicit.load() }
    try "COMPOSE_FILE=compose.yaml\n".write(
      to: directory.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    let dotenv = ProjectLoader(
      options: Options(command: "ps", flags: flags), environment: [:], directory: directory)
    await #expect(throws: ComposeError.self) { try await dotenv.load() }
  }

  @Test func recreatesForRuntimeChangesButNotScaleOrBuildMetadata() throws {
    var project = Project(
      name: "demo", directory: .temporaryDirectory, files: [],
      model: [
        "services": [
          "app": ["image": "alpine", "volumes": [["source": "data", "target": "/srv"]]]
        ],
        "volumes": ["data": ["name": "demo_data"]],
      ])
    let original = try project.serviceHash("app")
    project.model["services"]["app"]["scale"] = 3
    project.model["services"]["app"]["build"] = ["context": "."]
    #expect(try project.serviceHash("app") == original)
    project.model["volumes"]["data"]["name"] = "replacement"
    #expect(try project.serviceHash("app") != original)
  }
}
