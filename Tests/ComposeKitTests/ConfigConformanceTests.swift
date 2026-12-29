import Foundation
import Testing

@testable import ComposeKit

struct ConfigConformanceTests {
  @Test(arguments: ["{}", "# no model", "version: '3'"])
  func configRejectsAnEmptyRoot(_ source: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", source)
    #expect(try fixture.invoke(["config", "--quiet"]).status != 0)
  }

  @Test func configChecksEmptinessAfterMerging() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: {app: {image: alpine}}")
    try fixture.write("compose.override.yaml", "services: !reset {}")
    #expect(try fixture.invoke(["config", "--quiet"]).status != 0)

    try fixture.write("compose.override.yaml", "# empty override")
    try fixture.write("empty.yaml", "# empty include")
    try fixture.write("compose.yaml", "include: [empty.yaml]\nservices: {app: {image: alpine}}")
    let model = try Value.parseJSON(fixture.succeed(["config", "--format", "json"]))
    #expect(model["services"]["app"]["image"] == "alpine")

    try fixture.write("compose.yaml", "services: {}")
    #expect(try fixture.invoke(["config", "--quiet"]).status == 0)
  }

  @Test func typedConfigWarnsAboutSwarmResourceFieldsAndKeepsTheirValues() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      x-file: &source {file: token.txt}
      services: {app: {image: alpine, configs: [settings], secrets: [x-token]}}
      configs:
        settings: {content: defaults, labels: {ordinary: value}}
      secrets:
        x-token:
          <<: *source
          labels: [ordinary=value]
          driver_opts: {priority: 42, opaque: '1.25', x-option: kept}
      """)

    let args = ["-p", "probe", "config", "--format=json"]
    let typed = try fixture.invoke(args)
    #expect(typed.status == 0)
    let model = try Value.parseJSON(typed.output)
    #expect(model["configs"]["settings"]["labels"] == ["ordinary": "value"])
    let secret = model["secrets"]["x-token"]
    #expect(secret["labels"] == ["ordinary": "value"])
    #expect(secret["driver_opts"] == ["priority": "42", "opaque": "1.25", "x-option": "kept"])
    #expect(typed.error.contains("configs.settings.labels:"))
    #expect(typed.error.contains("secrets.x-token.labels:"))
    #expect(typed.error.contains("secrets.x-token.driver_opts:"))

    let raw = try fixture.invoke(args + ["--no-interpolate", "--no-normalize"])
    #expect(raw.status == 0)
    #expect(raw.error.isEmpty)
    let rawSecret = try Value.parseJSON(raw.output)["secrets"]["x-token"]
    #expect(rawSecret["driver_opts"] == ["priority": 42, "opaque": "1.25", "x-option": "kept"])
  }

  @Test func typedConfigYAMLOmitsTheReservedSecretValueMarker() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services: {app: {image: alpine, secrets: [token]}}
      secrets:
        token:
          environment: COMPOSE_PROJECT_NAME
          'x-#value': synthetic-marker
          x-doc: visible
      """)

    let text = try fixture.succeed(["-p", "probe", "config", "--format=yaml"])
    let model = try #require(ComposeYAML.parse(text).first)
    #expect(model["secrets"]["token"]["environment"] == "COMPOSE_PROJECT_NAME")
    #expect(model["secrets"]["token"]["x-doc"] == "visible")
    #expect(model["secrets"]["token"]["x-#value"].isNull)
    #expect(!text.contains("synthetic-marker"))
  }

  @Test(arguments: ["network_mode", "ipc", "pid", "uts"])
  func sharedNamespaceTakesPrecedenceOverVolumeDependency(_ field: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let source = """
      services:
        app:
          image: alpine
          \(field): service:db
          volumes_from: [db:ro, 'container:seed:ro']
        db: {image: busybox}
        unrelated: {image: busybox}
      """
    try fixture.write("compose.yaml", source)

    let args = ["config", "--format", "json", "app"]
    let selected = try Value.parseJSON(fixture.succeed(args))["services"]
    #expect(Set(selected.object.keys) == ["app", "db"])
    let dependencies = selected["app"]["depends_on"]
    #expect(
      dependencies == ["db": ["condition": "service_started", "required": true, "restart": true]])

    try fixture.write(
      "compose.override.yaml",
      """
      services:
        app:
          depends_on:
            db: {condition: service_healthy, restart: false}
      """)
    let explicit = try Value.parseJSON(fixture.succeed(args))["services"]["app"]["depends_on"]
    #expect(explicit == ["db": ["condition": "service_healthy", "required": true]])
  }

  @Test func rejectsLinksWithMultipleAliasSeparators() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app: {image: alpine, links: ['db:alias:extra']}
        db: {image: busybox}
      """)
    let result = try fixture.invoke(["config", "--quiet"])
    #expect(result.status == 1)
    #expect(result.error.contains("db:alias:extra"))
  }

  @Test(arguments: ["''", "'${OPTIONAL_PROJECT_DIRECTORY:-}'"])
  func emptyIncludeProjectDirectoryUsesTheFirstIncludedFile(_ projectDirectory: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "include: [component/compose.yaml]")
    try fixture.write(
      "component/compose.yaml",
      """
      include:
        - path: [inner/compose.yaml, inner/overlay.yaml]
          project_directory: \(projectDirectory)
      """)
    try fixture.write("component/app.env", "SOURCE=parent\n")
    try fixture.write("component/inner/.env", "SCOPED_IMAGE=busybox\n")
    try fixture.write("component/inner/app.env", "SOURCE=child\n")
    try fixture.write(
      "component/inner/compose.yaml",
      """
      services:
        app:
          image: '${SCOPED_IMAGE:-alpine}'
          env_file: stale.env
          volumes: [./old:/data]
      """)
    try fixture.write(
      "component/inner/overlay.yaml",
      """
      services:
        app:
          env_file: !override [app.env]
          volumes: !override [./new:/data]
      """)

    let args = ["-p", "probe", "config"]
    let root = try #require(realpath(fixture.directory.path, nil))
    defer { free(root) }
    for flags in [[], ["--no-path-resolution"]] {
      let output = try fixture.succeed(args + ["--format", "json"] + flags)
      let service = try Value.parseJSON(output)["services"]["app"]
      #expect(service["image"] == "busybox")
      #expect(service["environment"] == ["SOURCE": "child"])
      let relativePath = "component/inner/new"
      let source = flags.isEmpty ? String(cString: root) + "/" + relativePath : relativePath
      #expect(service["volumes"].array.map { $0["source"] } == [.string(source)])
    }

    let hash = try fixture.succeed(args + ["--hash", "*", "--no-path-resolution"])
    let expectedHash = "app e979f6daa2482e0d7a6273c5c788230c0cac7c08f9d945f2730e7fa7c8e34092\n"
    #expect(hash == expectedHash)
  }

  @Test(arguments: ["layers", "extends"])
  func resolvesMergedEnvironmentInTheNestedIncludeScope(_ merge: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      include:
        - path: outer.yaml
          project_directory: outer
          env_file: [first.env, second.env]
      services:
        control:
          image: busybox
          environment: {LOCAL: '${LOCAL:-root-fallback}'}
      """)
    try fixture.write(".env", "PARENT=project\n")
    try fixture.write("first.env", "PARENT=include-file\nSELECTED=first\n")
    try fixture.write("second.env", "SELECTED=second\nEXPANDED=${PARENT}/${SELECTED}\n")
    try fixture.write("outer/project/.env", "LOCAL=nested\nEMPTY=\nPARENT=inner\n")
    try fixture.write(
      "outer/project/app.env", "FROM_FILE=${LOCAL:-file-fallback}/${PARENT}\n")
    let inherited = """
      services:
        app:
          image: busybox
          env_file: app.env
          environment: [LOCAL, EMPTY, 'EXPANDED=${EXPANDED}']
        mapped:
          image: busybox
          environment: {LOCAL: null}
      """
    let overlay = """
      services:
        app:
          environment: {EXPLICIT: overlay, NUMBER: 1.0}
        mapped:
          environment: {EXPLICIT: overlay}
      """
    if merge == "layers" {
      try fixture.write(
        "outer.yaml",
        """
        include:
          - path: [definitions/compose.yaml, definitions/overlay.yaml]
            project_directory: project
        """)
      try fixture.write("outer/definitions/compose.yaml", inherited)
      try fixture.write("outer/definitions/overlay.yaml", overlay)
    } else {
      try fixture.write(
        "outer.yaml",
        "include: [{path: definitions/compose.yaml, project_directory: project}]")
      try fixture.write("outer/project/template.yaml", inherited)
      try fixture.write(
        "outer/definitions/compose.yaml",
        """
        services:
          app:
            extends: {file: template.yaml, service: app}
            environment: {EXPLICIT: overlay, NUMBER: 1.0}
          mapped:
            extends: {file: template.yaml, service: mapped}
            environment: {EXPLICIT: overlay}
        """)
    }

    let services = try fixture.config(["-p", "probe"], environment: ["PARENT": "host"])["services"]
    #expect(
      services["app"]["environment"] == [
        "EMPTY": "", "EXPLICIT": "overlay", "EXPANDED": "host/second", "FROM_FILE": "nested/host",
        "LOCAL": "nested", "NUMBER": "1",
      ])
    #expect(services["mapped"]["environment"] == ["EXPLICIT": "overlay", "LOCAL": "nested"])
    #expect(services["control"]["environment"] == ["LOCAL": "root-fallback"])
  }

  @Test func readsAQuotedTildeIncludeEnvFileRelativeToTheDeclaringProject() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      include:
        - path: definitions/compose.yaml
          project_directory: project
          env_file: "~/values.env"
      """)
    let home = fixture.directory.appendingPathComponent("home").path
    try fixture.write("home/values.env", "LOCAL=home\n")
    try fixture.write("~/values.env", "LOCAL=project-relative\n")
    try fixture.write("project/.env", "LOCAL=default\n")
    try fixture.write(
      "definitions/compose.yaml",
      "services: {app: {image: busybox, environment: {LOCAL: '${LOCAL:?required}'}}}")

    let model = try fixture.config(["-p", "probe"], environment: ["HOME": home])
    #expect(model["services"]["app"]["environment"] == ["LOCAL": "project-relative"])
  }

  @Test(arguments: ["env_file", "label_file"])
  func selectedConfigScopesServiceFilesToTargetsAndDependencies(_ unrelatedFile: String)
    async throws
  {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        profiles: [debug]
        depends_on: [db]
        label_file: metadata.labels
        env_file: data.env
        labels: {example.override: inline}
      db:
        image: alpine
        profiles: [debug]
        label_file: metadata.labels
        env_file: data.env
      unrelated:
        image: alpine
        \(unrelatedFile): missing
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try "example.source=from-file\nexample.override=from-file\n".write(
      to: directory.appendingPathComponent("metadata.labels"), atomically: true, encoding: .utf8)
    try "DATA=from-file\n".write(
      to: directory.appendingPathComponent("data.env"), atomically: true, encoding: .utf8)

    for (profile, target) in [([], "app"), (["--profile", "debug"], "a*")] {
      let flags = ["--format", "json", target]
      let config = try await render(in: directory, projectFlags: profile, flags: flags)
      #expect(Set(config["services"].object.keys) == ["app", "db"])
      for name in ["app", "db"] {
        #expect(config["services"][name]["labels"]["example.source"] == "from-file")
        #expect(config["services"][name]["environment"]["DATA"] == "from-file")
      }
      #expect(config["services"]["app"]["labels"]["example.override"] == "inline")

      let noEnv = try await render(
        in: directory, projectFlags: profile, flags: ["--no-env-resolution"] + flags)
      #expect(noEnv["services"]["app"]["environment"].isNull)
      #expect(noEnv["services"]["app"]["env_file"].array.count == 1)
      #expect(noEnv["services"]["app"]["labels"]["example.source"] == "from-file")
      #expect(noEnv["services"]["db"]["labels"]["example.source"] == "from-file")
    }

    let raw = try await render(
      in: directory, flags: ["--format", "json", "--no-interpolate", "app"])
    #expect(Set(raw["services"].object.keys) == ["app", "db", "unrelated"])
    #expect(raw["services"]["app"]["labels"] == ["example.override": "inline"])
    #expect(raw["services"]["db"]["labels"].isNull)
  }

  @Test func selectedConfigValidatesNewlyEnabledServicesAndResources() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    try """
    services:
      active: {image: alpine}
      app: {image: alpine, profiles: [debug], depends_on: [db]}
      db: {image: alpine, profiles: [debug], volumes: [missing:/data]}
      sibling: {image: alpine, profiles: [debug]}
    """.write(to: file, atomically: true, encoding: .utf8)

    let flags = ["--format", "json"]
    let sibling = try await render(in: directory, flags: flags + ["sibling"])
    #expect(Set(sibling["services"].object.keys) == ["sibling"])
    #expect(await Compose.run(["-f", file.path, "config", "--quiet", "app"]) != 0)
    let unchecked = try await render(in: directory, flags: ["--no-consistency"] + flags + ["app"])
    #expect(unchecked["services"]["db"]["volumes"].array.first?["source"] == "missing")
  }

  @Test func hashingWithoutInterpolationStillResolvesServiceFiles() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          profiles: [debug]
          label_file: metadata.labels
          env_file: data.env
      """)
    try fixture.write("metadata.labels", "example.source=from-file\n")
    try fixture.write("data.env", "DATA=from-file\n")

    let args = ["--profile", "debug", "config", "--hash", "app"]
    let expected = try fixture.succeed(args)
    #expect(expected.hasPrefix("app "))
    #expect(try fixture.succeed(args + ["--no-interpolate"]) == expected)
    #expect(try fixture.succeed(args + ["--no-interpolate", "--no-env-resolution"]) != expected)
  }

  @Test func explicitTargetsEnableProfilesBeforeValidatingDependencies() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.yaml")
    try """
    services:
      app: {image: alpine, profiles: [debug], depends_on: [db]}
      db: {image: alpine, profiles: [data]}
    """.write(to: file, atomically: true, encoding: .utf8)

    let profile = ["--profile", "debug"]
    let flags = ["--format", "json", "app"]
    #expect(
      await Compose.run(["-f", file.path] + profile + ["config", "--quiet", "app"]) != 0)
    let config = try await render(in: directory, projectFlags: profile, flags: flags + ["db"])
    #expect(Set(config["services"].object.keys) == ["app", "db"])
    #expect(config["services"]["app"]["depends_on"]["db"]["required"] == true)
  }

  @Test func explicitProfileActivationValidatesDependenciesOfAlreadyActiveServices() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app: {image: alpine, profiles: [debug]}
        client: {image: alpine, depends_on: [helper]}
        helper: {image: alpine, profiles: [debug], env_file: missing.env}
      """)

    let defaultConfig = try fixture.invoke(["config", "--quiet"])
    #expect(defaultConfig.status == 1)
    #expect(defaultConfig.error.contains("client depends on disabled service helper"))

    let args = ["config", "--format", "json", "app"]
    let selected = try Value.parseJSON(fixture.succeed(args))
    #expect(Set(selected["services"].object.keys) == ["app"])

    try fixture.write("compose.override.yaml", "services: {helper: {depends_on: [missing]}}")
    let invalid = try fixture.invoke(args)
    #expect(invalid.status == 1)
    #expect(invalid.error.contains("helper depends on undefined service missing"))
  }

  @Test func selectedConfigPrunesUnavailableOptionalDependencies() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        depends_on:
          required: {condition: service_started}
          optional: {condition: service_healthy, required: false}
      alone:
        image: alpine
        depends_on:
          optional: {condition: service_started, required: false}
      required: {image: alpine}
      optional: {image: alpine, profiles: [debug]}
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let full = try await render(in: directory, flags: ["--format", "json"])
    #expect(full["services"]["app"]["depends_on"]["optional"]["required"] == false)
    let selected = try await render(in: directory, flags: ["--format", "json", "app", "alone"])
    #expect(Set(selected["services"].object.keys) == ["app", "alone", "required"])
    #expect(
      selected["services"]["app"]["depends_on"] == [
        "required": ["condition": "service_started", "required": true]
      ])
    #expect(selected["services"]["alone"].object["depends_on"] == nil)
  }

  @Test func canonicalConfigOmitsJobsWhenAllAreDisabledByProfiles() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services: {app: {image: alpine}}
    jobs:
      archive:
        image: busybox
        profiles: [nightly]
        triggers: {manual: true}
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    let json = try await render(in: directory, flags: ["--format", "json"])
    #expect(json.object["jobs"] == nil)
    let yaml = try await render(in: directory)
    #expect(yaml.object["jobs"] == nil)
    let profiled = try await render(
      in: directory, projectFlags: ["--profile", "nightly"], flags: ["--format", "json"])
    #expect(profiled["jobs"]["archive"]["image"] == "busybox")
    let raw = try await render(in: directory, flags: ["--format", "json", "--no-interpolate"])
    #expect(raw["jobs"]["archive"]["image"] == "busybox")
  }

  @Test func canonicalConfigOmitsEmptyNetworkFieldsAndKeepsExplicitSwitches() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    services:
      app:
        image: alpine
        networks:
          bridge:
            aliases: []
            driver_opts: {}
            link_local_ips: []
            interface_name: ""
            ipv4_address: ""
            ipv6_address: ""
            mac_address: ""
            gw_priority: 0
            priority: -3
            use_service_name_alias: false
    networks:
      bridge:
        driver: ""
        driver_opts: {}
        labels: {}
        attachable: false
        internal: false
        enable_ipv4: false
        enable_ipv6: false
    """.write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)

    for flags in [["--format", "json"], []] {
      let config = try await render(in: directory, flags: flags)
      #expect(
        config["services"]["app"]["networks"]["bridge"]
          == ["priority": -3, "use_service_name_alias": false])
      var network: Object = ["name": "sample_bridge", "enable_ipv4": false, "enable_ipv6": false]
      if flags.contains("json") { network["ipam"] = [:] }
      #expect(config["networks"]["bridge"] == .object(network))
    }

    let raw = try await render(in: directory, flags: ["--format", "json", "--no-interpolate"])
    #expect(raw["services"]["app"]["networks"]["bridge"]["aliases"] == [])
    #expect(raw["networks"]["bridge"]["attachable"] == false)
  }

  private func render(
    in directory: URL, projectFlags: [String] = [], flags: [String] = []
  ) async throws -> Value {
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("config")
    let args =
      ["-p", "sample", "-f", input.path] + projectFlags + ["config", "-o", output.path] + flags
    try #require(await Compose.run(args) == 0)
    let contents = try String(contentsOf: output, encoding: .utf8)
    if flags.contains("json") { return try Value.parseJSON(contents) }
    return try #require(ComposeYAML.parse(contents).first)
  }
}
