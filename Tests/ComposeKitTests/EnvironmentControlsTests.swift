import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct EnvironmentControlsTests {
  @Test func rawFileDeclarationsKeepStringsAndEmptyFormatsUntilDecoding() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          env_file: &files
            - {path: one.env, required: "${OPTIONAL:-no}", format: ""}
            - {path: two.env, required: "false"}
          pre_start: [{image: helper, env_file: *files}]
      jobs:
        task: {image: alpine, triggers: {manual: true}, env_file: *files}
      """)
    let expected: Value = [
      ["path": "one.env", "required": "${OPTIONAL:-no}", "format": ""],
      ["path": "two.env", "required": "false"],
    ]
    let args = ["config", "--format=json", "--no-path-resolution"]
    for flags in [[], ["--no-normalize"]] {
      let raw = try Value.parseJSON(fixture.succeed(args + ["--no-interpolate"] + flags))
      let service = raw["services"]["app"]
      #expect(service["env_file"] == expected)
      #expect(service["pre_start"].array.first?["env_file"] == expected)
      #expect(raw["jobs"]["task"]["env_file"] == expected)
    }
    let saved = try Value.parseJSON(fixture.succeed(args + ["--no-env-resolution"]))
    #expect(
      saved["services"]["app"]["env_file"] == [
        ["path": "one.env", "required": false], ["path": "two.env", "required": false],
      ])
    #expect(try fixture.invoke(["config", "--quiet"]).status == 0)
    #expect(
      try fixture.invoke(["config", "--quiet"], environment: ["OPTIONAL": "bad"]).status == 1)
  }

  @Test func initStepsMergeFileDeclarationsAfterResolvingTheirPaths() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("a.env", "KEY=first\nFROM_KEY=$KEY\n")
    try fixture.write("b.env", "KEY=last\n")
    try fixture.write("setup.labels", "source=file\n")
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: alpine
          env_file: [{path: a.env, format: raw}]
          label_file: setup.labels
          pre_start:
            - env_file: [a.env, {path: a.env, format: raw}]
              label_file: [setup.labels, ./setup.labels]
            - env_file: [{path: a.env, required: false}]
        other:
          image: alpine
          env_file: a.env
          pre_start: [{env_file: [a.env, b.env, ./a.env]}]
      """)
    let services = try fixture.config([])["services"]
    let first = try #require(services["app"]["pre_start"].array.first)
    #expect(first["environment"]["FROM_KEY"] == "first")
    #expect(first["label_file"].array.count == 1)
    #expect(services["app"]["environment"]["FROM_KEY"] == "$$KEY")
    #expect(services["other"]["pre_start"].array.first?["environment"]["KEY"] == "last")
    let args = ["config", "--format=json", "--no-env-resolution", "--no-path-resolution"]
    let saved = try Value.parseJSON(fixture.succeed(args))
    let steps = saved["services"]["app"]["pre_start"].array
    #expect(steps.first?["env_file"] == [["path": "a.env", "format": "raw"], ["path": "a.env"]])
    #expect(steps.first?["label_file"] == ["setup.labels", "./setup.labels"])
    #expect(
      steps.last?["env_file"] == [
        ["path": "a.env", "format": "raw"], ["path": "a.env", "required": false],
      ])
  }

  @Test func rawConfigUsesTheProjectNameWithoutExposingOtherValues() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services: {app: {image: alpine, configs: [name, other], secrets: [token]}}
      configs:
        name: {environment: COMPOSE_PROJECT_NAME}
        other: {environment: OTHER}
      secrets:
        token: {environment: COMPOSE_PROJECT_NAME}
      """)
    let args = ["-p", "demo", "config", "--format=json"]
    for flags in [[], ["--no-normalize"]] {
      let text = try fixture.succeed(
        args + ["--no-interpolate"] + flags, environment: ["OTHER": "host-value"])
      let raw = try Value.parseJSON(text)
      #expect(raw["configs"]["name"]["content"] == "demo")
      #expect(raw["configs"]["other"]["content"].isNull)
      #expect(raw["secrets"]["token"]["x-#value"].isNull)
      #expect(!text.contains("host-value"))
    }
    #expect(try Value.parseJSON(fixture.succeed(args))["configs"]["name"]["content"].isNull)
  }

  @Test func rawIncludesResolveOnlyTheirOwnEnvironmentAndTheProjectName() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "ROOT=root\n")
    try fixture.write("compose.yaml", "include: [component/compose.yaml]")
    try fixture.write("component/compose.yaml", "include: [inner/compose.yaml]")
    try fixture.write("component/.env", "SHARED=outer\n")
    try fixture.write(
      "component/inner/.env",
      "SHARED=inner\nLOCAL=value\nEMPTY=\nFROM_HOST=${HOST_ONLY:-absent}\n")
    try fixture.write(
      "component/inner/compose.yaml",
      """
      services:
        app:
          image: alpine
          environment: &vars [SHARED, LOCAL, EMPTY, ROOT, HOST_ONLY, FROM_HOST, COMPOSE_PROJECT_NAME]
          pre_start: [{image: helper, environment: [LOCAL]}]
        mapped:
          image: alpine
          environment: {LOCAL: null}
      jobs:
        task: {image: alpine, environment: *vars, triggers: {manual: true}}
      """)
    let host = ["HOST_ONLY": "host-only", "SHARED": "host"]
    let expected: Value = [
      "SHARED=outer", "LOCAL=value", "EMPTY=", "ROOT", "HOST_ONLY", "FROM_HOST=absent",
      "COMPOSE_PROJECT_NAME=demo",
    ]
    let args = ["-p", "demo", "config", "--format=json", "--no-interpolate"]
    for flags in [[], ["--no-normalize"], ["--no-env-resolution"], ["--no-path-resolution"]] {
      let text = try fixture.succeed(args + flags, environment: host)
      #expect(!text.contains("host-only"))
      let model = try Value.parseJSON(text)
      #expect(model["services"]["app"]["environment"] == expected)
      #expect(model["jobs"]["task"]["environment"] == expected)
      #expect(model["services"]["mapped"]["environment"] == ["LOCAL": .null])
      let step = try #require(model["services"]["app"]["pre_start"].array.first)
      #expect(step["environment"].strings.contains("LOCAL"))
      #expect(!step["environment"].strings.contains("LOCAL=value"))
    }
    let service = try fixture.config(["-p", "demo"], environment: host)["services"]["app"]
    #expect(service["environment"]["SHARED"] == "host")
    #expect(service["environment"]["ROOT"] == "root")
    #expect(service["environment"]["FROM_HOST"] == "host-only")
  }

  @Test func configKeepsJobFilesAsDeclarationsUntilTheJobRuns() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services: {web: {image: alpine}}
      jobs:
        task:
          image: alpine
          triggers: {manual: true}
          label_file: [missing.labels]
          env_file: missing.env
          labels: [source=manual]
      """)
    let job = try fixture.config([])["jobs"]["task"]
    #expect(job["labels"] == ["source": "manual"])
    #expect(job["label_file"].strings.first?.hasSuffix("/missing.labels") == true)
    #expect(job["env_file"].array.first?["path"].string?.hasSuffix("/missing.env") == true)
    let result = try fixture.invoke(["--dry-run", "run", "task"])
    #expect(result.status == 1)
    #expect(result.error.contains("missing.env"))
    try fixture.write("missing.env", "NAME=task")
    let missingLabels = try fixture.invoke(["--dry-run", "run", "task"])
    #expect(missingLabels.status == 1)
    #expect(missingLabels.error.contains("missing.labels"))
  }

  @Test func configResolvesBareNamesAtTheSelectedLoadingStage() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        mapped:
          image: alpine
          environment: &vars {PARENT: null}
          pre_start: [{image: helper, environment: [STEP]}]
        listed: {image: alpine, environment: [PARENT]}
      jobs:
        task: {image: alpine, triggers: {manual: true}, environment: *vars}
      """)
    for normalize in [true, false] {
      for resolve in [true, false] {
        let flags =
          (normalize ? [] : ["--no-normalize"]) + (resolve ? [] : ["--no-env-resolution"])
        let output = try fixture.succeed(
          ["config", "--format=json"] + flags, environment: ["PARENT": "main", "STEP": "step"])
        let model = try Value.parseJSON(output)
        let service = model["services"]["mapped"]
        let step = try #require(service["pre_start"].array.first)
        #expect(model["services"]["listed"]["environment"]["PARENT"] == "main")
        #expect(service["environment"]["PARENT"] == (normalize || resolve ? "main" : .null))
        #expect(model["jobs"]["task"]["environment"]["PARENT"] == (normalize ? "main" : .null))
        #expect(step["environment"]["STEP"] == (resolve ? "step" : .null))
        #expect(step["environment"].object["PARENT"] == (normalize ? .string("main") : nil))
      }
    }
  }

  @Test func bareRootValidatesDefaultsWhileExplicitHelpBypassesThem() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let environment = ["COMPOSE_PARALLEL_LIMIT": "bad-limit"]
    let bare = try fixture.invoke([], environment: environment)
    #expect(bare.status == 1 && bare.output.isEmpty)
    #expect(bare.error.contains("COMPOSE_PARALLEL_LIMIT"))
    #expect(!bare.error.contains("bad-limit"))
    let help = try fixture.succeed(["--help"], environment: environment)
    #expect(help.hasPrefix("Usage:  container compose "))
    #expect(try fixture.succeed([]) == help)
  }

  @Test func projectOptionsFollowFlagHostAndDotenvPrecedence() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "project/compose.yaml",
      #"""
      name: declared
      services:
        app:
          build: .
          environment: {SHARED: "${SHARED}", PROJECT_ONLY: "${PROJECT_ONLY}"}
        debug:
          image: busybox
          profiles: [debug]
        extras:
          image: alpine
          profiles: [extras]
      """#)
    try fixture.write("project/override.yaml", "services: {app: {command: [overlay]}}")
    try fixture.write(
      "project/.env",
      """
      SHARED=project
      PROJECT_ONLY=secondary
      COMPOSE_COMPATIBILITY=TrUe
      """)
    try fixture.write(
      ".env",
      """
      COMPOSE_FILE=project/compose.yaml|project/override.yaml
      COMPOSE_PATH_SEPARATOR=|
      COMPOSE_PROJECT_NAME=dotenv-name
      COMPOSE_PROFILES=  debug
      SHARED=local
      """)
    let resolved = try fixture.config([])
    #expect(resolved["name"] == "dotenv-name")
    #expect(resolved["services"].object.keys.sorted() == ["app", "debug"])
    #expect(resolved["services"]["app"]["command"] == ["overlay"])
    #expect(
      resolved["services"]["app"]["environment"] == [
        "SHARED": "local", "PROJECT_ONLY": "secondary",
      ])
    #expect(try fixture.succeed(["config", "--images"]).contains("dotenv-name_app\n"))

    let host = [
      "COMPOSE_PROJECT_NAME": "from-host", "COMPOSE_PROFILES": "extras", "SHARED": "host",
    ]
    let hostResolved = try fixture.config(["-p", ""], environment: host)
    #expect(hostResolved["name"] == "from-host")
    #expect(hostResolved["services"].object.keys.sorted() == ["app", "extras"])
    #expect(hostResolved["services"]["app"]["environment"]["SHARED"] == "host")
    let explicit = try fixture.config(["-p", "from-flag", "--profile", "debug"], environment: host)
    #expect(explicit["name"] == "from-flag")
    #expect(explicit["services"].object.keys.sorted() == ["app", "debug"])
    let explicitFiles = try fixture.config(
      ["-f", "compose.yaml"], environment: ["COMPOSE_FILE": "missing.yaml"])
    #expect(explicitFiles["services"].object.keys.sorted() == ["app"])
    let implicitDirectory = try fixture.config(
      ["-f", "project/compose.yaml", "--project-directory", ""])
    #expect(implicitDirectory["services"]["app"]["environment"]["SHARED"] == "project")
  }

  @Test func environmentFileSelectionAndDisableFlags() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      ".env", "COMPOSE_PROJECT_NAME=from-default\nCOMPOSE_ENV_FILES=missing.env\n")
    try fixture.write("first.env", "BASE_NAME=first\nCOMPOSE_PROJECT_NAME=$BASE_NAME\n")
    try fixture.write("second.env", "BASE_NAME=second\nCOMPOSE_PROJECT_NAME=$BASE_NAME\n")
    let files = ["COMPOSE_ENV_FILES": ",first.env,,second.env,"]
    #expect(try fixture.config([])["name"] == "from-default")
    #expect(try fixture.config([], environment: files)["name"] == "second")
    #expect(
      try fixture.config(
        [], environment: files.merging(["BASE_NAME": "from-host"]) { _, host in host })["name"]
        == "from-host")
    #expect(
      try fixture.config(["--env-file", "first.env"], environment: files)["name"] == "first")
    #expect(
      try fixture.config([], environment: ["COMPOSE_DISABLE_ENV_FILE": "T"])["name"] == "base")
    let invalid = try fixture.invoke(
      ["config", "-q"], environment: ["COMPOSE_DISABLE_ENV_FILE": "yes"])
    #expect(invalid.status != 0 && invalid.error.contains("COMPOSE_DISABLE_ENV_FILE"))
    #expect(
      try fixture.config(
        ["--env-file", "first.env"], environment: ["COMPOSE_DISABLE_ENV_FILE": "yes"])["name"]
        == "first")
    try fixture.write(
      "compose.yaml",
      #"services: {app: {image: 'alpine:3', environment: {ENTRY: "${ENTRY:-disabled}"}}}"#)
    try fixture.write(
      ".env",
      "COMPOSE_DISABLE_ENV_FILE=true\nCOMPOSE_PROJECT_NAME=retained\nENTRY=from-default\n")
    let disabled = try fixture.config([])
    #expect(disabled["name"] == "retained")
    #expect(disabled["services"]["app"]["environment"]["ENTRY"] == "disabled")
  }

  @Test func emptyPathSeparatorUsesDefaultAndExplicitEmptyComposeFileFails() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("overlay.yaml", "services: {app: {command: [overlay]}}")
    let resolved = try fixture.config(
      [], environment: ["COMPOSE_FILE": "compose.yaml:overlay.yaml", "COMPOSE_PATH_SEPARATOR": ""])
    #expect(resolved["services"]["app"]["command"] == ["overlay"])
    let empty = try fixture.invoke(["config", "-q"], environment: ["COMPOSE_FILE": ""])
    #expect(empty.status != 0 && empty.error.contains("COMPOSE_FILE"))
  }

  @Test func selectedComposeFileErrorsIdentifyTheSelectionSource() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("subdir/keep.txt", "")
    for path in ["missing.yaml", "subdir"] {
      let result = try fixture.invoke(["config", "-q"], environment: ["COMPOSE_FILE": path])
      #expect(result.status != 0 && result.output.isEmpty)
      #expect(result.error.contains("\"\(path)\" set by COMPOSE_FILE environment variable"))
      if path == "subdir" { #expect(result.error.contains("is a directory")) }
    }
    try FileManager.default.createSymbolicLink(
      atPath: fixture.directory.appendingPathComponent("linked.yaml").path,
      withDestinationPath: "compose.yaml")
    #expect(try fixture.config([], environment: ["COMPOSE_FILE": "linked.yaml"])["name"] == "base")
    try fixture.write("compose.override.yml/keep.txt", "")
    let discovered = try fixture.invoke(["config", "-q"])
    #expect(discovered.status != 0 && discovered.output.isEmpty)
    #expect(discovered.error.contains("found by default file discovery"))
    #expect(discovered.error.contains("is a directory"))
  }

  @Test func shorthandEqualsCanSelectAComposeFileNamedEquals() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("=", "name: equals\nservices: {app: {image: alpine}}")
    #expect(try fixture.config(["-f="])["name"] == "equals")
    #expect(try fixture.config(["-f=="])["name"] == "equals")
    let empty = try fixture.invoke(["--file=", "config", "-q"])
    #expect(empty.status != 0 && empty.error.contains("empty Compose file path"))
  }

  @Test func anEmptyConfigFlagClearsItsEarlierValue() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let output = fixture.directory.appendingPathComponent("saved.json")
    try fixture.write("saved.json", "previous output")
    let result = try fixture.succeed([
      "config", "-o", "saved.json", "--output=", "--hash", "app", "--hash=", "--format=json",
    ])
    #expect(try Value.parseJSON(result)["services"]["app"]["image"] == "alpine:3")
    #expect(try String(contentsOf: output, encoding: .utf8) == "previous output")
  }

  @Test func explicitCommandsKeepFileFlagsAfterTheVersionFlag() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("selected.yaml", "services: {selected: {image: alpine}}")
    let services = try fixture.succeed(["-vfselected.yaml", "config", "--services"])
    #expect(services == "selected\n")
    let version = try fixture.succeed(["--version", "-f", "selected.yaml", "version", "--short"])
    #expect(version == "\(Compose.version)\n")
    let shortcut = try fixture.succeed(["-v", "-fjson"])
    #expect(try Value.parseJSON(shortcut)["version"].string == Compose.version)
  }

  @Test(arguments: [
    "--services", "--volumes", "--networks", "--models", "--profiles", "--images",
    "--hash=*", "--variables", "--environment",
  ])
  func configListingsLeaveTheOutputFileAlone(_ listing: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: listed
      services:
        app:
          image: alpine
          environment: {MESSAGE: "${MESSAGE:-hi}"}
          volumes: [data:/data]
        extra: {image: alpine, profiles: [test]}
      volumes: {data: {}}
      """)
    try fixture.write("saved.yaml", "prior contents")
    let args = ["config", listing]
    let direct = try fixture.succeed(args)
    if listing != "--models" { #expect(!direct.isEmpty) }
    let redirected = try fixture.succeed(args + ["--output", "saved.yaml"])
    #expect(redirected == direct)
    let file = fixture.directory.appendingPathComponent("saved.yaml")
    #expect(try String(contentsOf: file, encoding: .utf8) == "prior contents")
  }

  @Test func configWritesTheRenderedModelToALiteralDashPath() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let output = try fixture.succeed(["config", "--format=json", "--output=-"])
    #expect(output.isEmpty)
    let file = fixture.directory.appendingPathComponent("-")
    let saved = try Value.parseJSON(String(contentsOf: file, encoding: .utf8))
    #expect(saved["services"]["app"]["image"] == "alpine:3")
  }

  @Test(arguments: ["regular", "symlink", "hardlink", "dangling"])
  func configWritesThroughAnExplicitOutputPath(_ kind: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let output = fixture.directory.appendingPathComponent("result")
    let target = kind == "regular" ? output : fixture.directory.appendingPathComponent("target")
    if kind != "dangling" {
      try fixture.write(target.lastPathComponent, String(repeating: "old contents\n", count: 1024))
      try manager.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
    }
    if kind == "symlink" || kind == "dangling" {
      try manager.createSymbolicLink(atPath: output.path, withDestinationPath: "target")
    }
    if kind == "hardlink" {
      try manager.linkItem(at: target, to: output)
    }
    let before = kind == "dangling" ? nil : try manager.attributesOfItem(atPath: target.path)

    let args = ["config", "--format=json"]
    let expected = try fixture.succeed(args)
    let result = try fixture.succeed(args + ["--output", "result"])
    #expect(result.isEmpty)
    #expect(try String(contentsOf: target, encoding: .utf8) == expected)
    #expect(try String(contentsOf: output, encoding: .utf8) == expected)
    let after = try manager.attributesOfItem(atPath: target.path)
    if let before {
      #expect(after[.systemFileNumber] as? NSNumber == before[.systemFileNumber] as? NSNumber)
      #expect(after[.posixPermissions] as? NSNumber == 0o640)
    }
    if kind == "symlink" || kind == "dangling" {
      #expect(try manager.destinationOfSymbolicLink(atPath: output.path) == "target")
    }
    if kind == "hardlink" {
      let link = try manager.attributesOfItem(atPath: output.path)
      #expect(link[.systemFileNumber] as? NSNumber == after[.systemFileNumber] as? NSNumber)
    }
  }

  @Test func configRejectsSpecialOutputWithoutReplacingIt() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let fifo = fixture.directory.appendingPathComponent("output.fifo").path
    try #require(mkfifo(fifo, 0o600) == 0)
    let reader = open(fifo, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    try #require(reader >= 0)
    defer { close(reader) }
    let result = try fixture.invoke(["config", "--output", "output.fifo"])
    #expect(result.status != 0)
    #expect(result.output.isEmpty)
    #expect(result.error.contains("output.fifo"))
    var info = stat()
    try #require(lstat(fifo, &info) == 0)
    #expect(info.st_mode & S_IFMT == S_IFIFO)
  }

  @Test(.enabled(if: geteuid() != 0))
  func configReportsAnUnwritableOutputWithoutReplacingIt() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("result")
    try fixture.write("result", "prior contents")
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path.path)

    let result = try fixture.invoke(["config", "--output", "result"])
    #expect(result.status != 0)
    #expect(result.output.isEmpty)
    #expect(result.error.contains("result"))
    #expect(try String(contentsOf: path, encoding: .utf8) == "prior contents")
  }

  @Test func configDoesNotCreateMissingOutputParents() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["config", "--output", "missing/result"])
    #expect(result.status != 0)
    #expect(result.output.isEmpty)
    #expect(result.error.contains("missing/result"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("missing").path))
  }

  @Test func configUsesTheSelectedListingModeBeforeValidatingRenderingFlags() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("saved.yaml", "previous output")
    let modes = ["--variables", "--images", "--hash=missing", "--services"]
    for flags in [modes, modes.reversed().map { $0 }] {
      let output = try fixture.succeed(
        ["config", "missing", "--format=unknown", "--quiet", "-o", "saved.yaml"] + flags)
      #expect(output == "app\n")
    }
    let file = fixture.directory.appendingPathComponent("saved.yaml")
    #expect(try String(contentsOf: file, encoding: .utf8) == "previous output")
    let variables = try fixture.succeed(["config", "--quiet", "--variables", "--format=yaml"])
    #expect(variables.isEmpty)
    let full = try fixture.invoke(["config", "--format=unknown"])
    #expect(full.status == 1)
    #expect(full.error.contains("config --format expects yaml or json"))
  }

  @Test func projectListRejectsEachMalformedFilterBeforeHelpAndEnvironmentControls() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let invalidEnvironment = ["COMPOSE_PARALLEL_LIMIT": "invalid"]
    for filters in [["bad", "name=base"], ["name=base", "bad"]] {
      let result = try fixture.invoke(
        ["ls", "--filter", filters[0], "--filter", filters[1], "--help"],
        environment: invalidEnvironment)
      #expect(result.status == 1 && result.output.isEmpty)
      #expect(result.error.contains("bad format of filter"))
    }
    let help = try fixture.succeed(
      ["ls", "--filter=unknown=value", "--help"], environment: invalidEnvironment)
    #expect(help.hasPrefix("Usage:  container compose ls "))
  }

  @Test func invalidExplicitProjectNameIsRejectedBeforeLoadingTheModel() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("invalid.yaml", "services: [")
    for arguments in [
      ["-f", "invalid.yaml", "config", "-q"],
      ["config", "--variables"],
    ] {
      let result = try fixture.invoke(["-p", "invalid name"] + arguments)
      #expect(result.status != 0 && result.output.isEmpty)
      #expect(result.error.contains("invalid project name \"invalid name\""))
    }
  }

  @Test func compatibilityEnvironmentAcceptsLegacyYesValue() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "name: base\nservices: {app: {build: '.'}}")
    for (value, image) in [(" Y ", "base_app"), ("yes", "base-app")] {
      let output = try fixture.succeed(
        ["config", "--images"], environment: ["COMPOSE_COMPATIBILITY": value])
      #expect(output == image + "\n")
    }
  }

  @Test func quotedTildesInProjectPathsStayRelativeToTheInvocation() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("~/compose.yaml", "name: literal\nservices: {app: {image: alpine}}")
    for flags in [["-f", "~/compose.yaml"], ["--project-directory", "~/"]] {
      #expect(try fixture.config(flags)["name"] == "literal")
    }
    #expect(
      try fixture.config([], environment: ["COMPOSE_FILE": "~/compose.yaml"])["name"] == "literal")
  }

  @Test func envFilePathsExpandAfterTheCommandReadsItsDefaults() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("alt.env", "COMPOSE_PROJECT_NAME=home\nVALUE=home\n")
    try fixture.write(
      "compose.yaml", #"services: {app: {image: alpine, environment: {VALUE: "${VALUE}"}}}"#)
    let flags = ["--env-file", "~/alt.env"]
    let missing = try fixture.invoke(flags + ["config", "-q"])
    #expect(missing.status != 0 && missing.error.contains("~/alt.env"))
    try fixture.write("~/alt.env", "COMPOSE_PROJECT_NAME=literal\nVALUE=literal\n")
    for project in [
      try fixture.config(flags),
      try fixture.config([], environment: ["COMPOSE_ENV_FILES": "~/alt.env"]),
    ] {
      #expect(project["name"] == "literal")
      #expect(project["services"]["app"]["environment"]["VALUE"] == "home")
    }
  }

  @Test func deprecatedWorkdirChangesTheProjectAfterSelectingCommandDefaults() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "COMPOSE_PROJECT_NAME=outer\nVALUE=outer\n")
    try fixture.write(
      "nested/.env", "COMPOSE_PARALLEL_LIMIT=bad\nCOMPOSE_PROJECT_NAME=inner\nVALUE=inner\n")
    try fixture.write(
      "nested/compose.yaml", #"services: {app: {image: alpine, environment: {VALUE: "${VALUE}"}}}"#)
    let legacy = try fixture.config(["--workdir", "nested"])
    #expect(legacy["name"] == "outer")
    #expect(legacy["services"]["app"]["environment"]["VALUE"] == "inner")
    let modern = try fixture.invoke(["--project-directory", "nested", "config", "-q"])
    #expect(modern.status != 0 && modern.error.contains("COMPOSE_PARALLEL_LIMIT"))
    let explicit = try fixture.config(["--project-directory", "nested", "--parallel", "1"])
    #expect(explicit["name"] == "inner")
  }

  @Test func dotenvControlsAreValidatedBeforeProjectLoadingAndRedactValues() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      ".env",
      """
      COMPOSE_PARALLEL_LIMIT=parallel-private-value
      COMPOSE_PROGRESS=progress-private-value
      COMPOSE_ANSI=always
      """)
    let invalidParallel = try fixture.invoke(["--progress", "quiet", "config", "--variables"])
    #expect(invalidParallel.status != 0 && invalidParallel.error.contains("COMPOSE_PARALLEL_LIMIT"))
    #expect(!invalidParallel.error.contains("parallel-private-value"))
    let dotenvProgress = try fixture.invoke(["--parallel", "1", "config", "--variables"])
    #expect(dotenvProgress.status == 0 && dotenvProgress.error.isEmpty)
    let invalidProgress = try fixture.invoke(
      ["--parallel", "1", "config", "--variables"],
      environment: ["COMPOSE_PROGRESS": "progress-private-value"])
    #expect(invalidProgress.status != 0 && invalidProgress.error.contains("COMPOSE_PROGRESS"))
    #expect(!invalidProgress.error.contains("progress-private-value"))
    let host = ["COMPOSE_PARALLEL_LIMIT": "1", "COMPOSE_PROGRESS": "plain"]
    let conflict = try fixture.invoke(["config", "-q"], environment: host)
    #expect(conflict.status != 0 && conflict.error.contains("ANSI support is forced"))
    let hostANSI = host.merging(["COMPOSE_ANSI": "never"]) { _, override in override }
    #expect(try fixture.succeed(["config", "-q"], environment: hostANSI).isEmpty)
    #expect(try fixture.succeed(["--ansi", "auto", "config", "-q"], environment: host).isEmpty)
    #expect(
      try fixture.succeed(["--parallel", "1", "--progress", "quiet", "config", "-q"]).isEmpty)
  }

  @Test func dotenvANSIColorsLogsWithoutExportingProjectDotenvToBackend() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "COMPOSE_ANSI=always\nCOMPOSE_ENV_TEST_PRIVATE=should-stay-local\n")
    try fixture.writeInventory(service: "app")
    let color = try fixture.succeed(["logs"])
    #expect(color.contains("\u{1B}[36mapp-1  | \u{1B}[0mfixture output"))
    let noColor = try fixture.succeed(["logs"], environment: ["NO_COLOR": "1"])
    #expect(noColor == "app-1  | fixture output\n")
    let explicit = try fixture.succeed(["--ansi", "never", "logs"])
    #expect(explicit == noColor)
  }

  @Test func remoteResourceFlagsRejectMalformedValuesBeforeConnecting() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(".env", "COMPOSE_ANSI=always\n")
    let remote = ["-f", "oci://127.0.0.1:1/project:tag", "--progress", "plain", "config", "-q"]
    let disabled = try fixture.invoke(remote, environment: ["COMPOSE_EXPERIMENTAL_OCI_REMOTE": "F"])
    #expect(disabled.status != 0 && disabled.error.contains("OCI remote resource is disabled"))
    let invalid = try fixture.invoke(
      remote, environment: ["COMPOSE_EXPERIMENTAL_OCI_REMOTE": "private-test-value"])
    #expect(invalid.status != 0 && invalid.error.contains("expects a boolean value"))
    #expect(!invalid.error.contains("private-test-value"))
  }

  @Test func orphanControlsRespectExplicitFalseAndRejectConflicts() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.writeInventory(service: "orphan")
    try fixture.write(".env", "COMPOSE_REMOVE_ORPHANS=' TrUe '\nCOMPOSE_IGNORE_ORPHANS=T\n")
    let preview = ["--dry-run", "up", "--no-start"]
    let conflict = try fixture.invoke(preview)
    #expect(
      conflict.status != 0 && conflict.error.contains("cannot combine COMPOSE_IGNORE_ORPHANS"))
    let keep = try fixture.invoke(preview + ["--remove-orphans=false"])
    #expect(keep.status == 0 && !keep.error.contains("base-orphan-1"))
    let remove = try fixture.invoke(preview, environment: ["COMPOSE_IGNORE_ORPHANS": "0"])
    #expect(remove.status == 0 && remove.error.contains("container delete base-orphan-1"))
    let legacyYes = try fixture.invoke(
      preview, environment: ["COMPOSE_IGNORE_ORPHANS": "0", "COMPOSE_REMOVE_ORPHANS": "Y"])
    #expect(legacyYes.status == 0 && legacyYes.error.contains("container delete base-orphan-1"))
    let warn = try fixture.invoke(
      preview, environment: ["COMPOSE_IGNORE_ORPHANS": "0", "COMPOSE_REMOVE_ORPHANS": "false"])
    #expect(warn.status == 0 && warn.error.contains("orphan"))
    #expect(!warn.error.contains("container delete base-orphan-1"))
    let scale = try fixture.invoke(
      ["--dry-run", "scale", "app=1"], environment: ["COMPOSE_IGNORE_ORPHANS": "0"])
    #expect(scale.status == 0 && !scale.error.contains("container delete base-orphan-1"))
  }
}

struct EnvironmentControlsFixture {
  let directory: URL

  init() throws {
    directory = try envFixtureDirectory()
    try write(
      "compose.yaml", "name: base\nservices: {app: {image: 'alpine:3', network_mode: none}}")
    try write("inventory.json", "[]")
    try write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      [ -z "${COMPOSE_ENV_TEST_PRIVATE:-}" ] || exit 90
      case "$1" in
        list) cat inventory.json ;;
        logs) printf 'fixture output\n' ;;
        network|volume) printf '[]\n' ;;
        image) printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]\n' 1 ;;
        *) exit 91 ;;
      esac
      """#)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("container").path)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ path: String, _ contents: String) throws {
    let file = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: file)
  }

  func writeInventory(service: String) throws {
    let inventory: Value = [
      [
        "id": .string("base-\(service)-1"),
        "configuration": [
          "labels": [
            "com.docker.compose.project": "base", "com.docker.compose.service": .string(service),
            "com.docker.compose.config-hash": "fixture",
          ],
          "image": ["reference": "alpine:3"],
        ],
        "status": ["state": "stopped"],
      ]
    ]
    try write("inventory.json", inventory.json())
  }

  func config(_ arguments: [String], environment: [String: String] = [:]) throws -> Value {
    try Value.parseJSON(
      succeed(arguments + ["config", "--format", "json"], environment: environment))
  }

  func succeed(_ arguments: [String], environment: [String: String] = [:]) throws -> String {
    let result = try invoke(arguments, environment: environment)
    try #require(result.status == 0, Comment(rawValue: result.error))
    return result.output
  }

  func invoke(
    _ arguments: [String], environment: [String: String] = [:], in currentDirectory: URL? = nil
  ) throws -> (status: Int32, output: String, error: String) {
    let result = try invokeBytes(arguments, environment: environment, in: currentDirectory)
    return (
      result.status, String(decoding: result.output, as: UTF8.self),
      String(decoding: result.error, as: UTF8.self)
    )
  }

  func invokeBytes(
    _ arguments: [String], environment: [String: String] = [:], in currentDirectory: URL? = nil
  ) throws -> (status: Int32, output: Data, error: Data) {
    let child = Process()
    child.executableURL = try composeExecutable()
    child.currentDirectoryURL = currentDirectory ?? directory
    child.arguments = arguments
    child.environment = [
      "PATH": "\(directory.path):/usr/bin:/bin",
      "HOME": directory.path,
      "CFFIXED_USER_HOME": directory.path,
    ].merging(environment) { _, value in value }
    child.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    let stderr = Pipe()
    child.standardOutput = stdout
    child.standardError = stderr
    try child.run()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    let error = stderr.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (child.terminationStatus, output, error)
  }
}
