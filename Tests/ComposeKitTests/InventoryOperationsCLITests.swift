import Foundation
import Testing

struct InventoryOperationsCLITests {
  @Test(arguments: [
    (["export", "app"], "export in.ventory-app-1"),
    (["images", "--format", "json", "app"], "in.ventory-app-1"),
    (["ps", "-q", "app"], "in.ventory-app-1"),
    (["logs", "--no-log-prefix", "app"], "logs In.VENtory-app-1"),
    (["stats", "--no-stream", "app"], "In.VENtory-app-1"),
  ])
  func projectLabelsUseTheCommandSpecificSpelling(_ command: [String], _ expected: String) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    let mixed = "In.VENtory"
    let flag = try fixture.invoke(["-p", mixed] + command, projectName: "other")
    let environment = try fixture.invoke(command, projectName: mixed)
    for result in [flag, environment] {
      #expect(result.status == 0 && result.text.contains(expected), Comment(rawValue: result.text))
      #expect(!result.text.contains("inventory-app-1"))
      #expect(!result.text.contains("other-app-1"))
    }
  }

  @Test func execValidatesTheExplicitFlagAndUsesAnEnvironmentLabel() throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    let command = ["exec", "-T", "app", "true"]
    let flag = try fixture.invoke(["-p", "In.VENtory"] + command)
    #expect(flag.status == 1 && flag.text.contains("invalid project name"))
    let environment = try fixture.invoke(command, projectName: "In.VENtory")
    #expect(environment.status == 0 && environment.text.contains("in.ventory-app-1"))
  }

  @Test(arguments: [
    (["exec", "-T", "-e", "CHANNEL", "app", "true"], "CHANNEL=fixture"),
    (["--dry-run", "cp", "--index", "3", "app:/payload", "-"], "[dry-run] container export"),
    (["attach", "--no-stdin", "app"], "logs inventory-app-1"),
    (["port", "app", "80"], "127.0.0.1:18080"),
    (["top", "app"], "inventory-app-1"),
    (["stats", "--no-stream", "app"], "inventory-app-1"),
    (["images", "--format", "json", "app"], "inventory-app-1"),
    (["--dry-run", "commit", "app", "test/snapshot"], "inventory-app-1"),
    (["export", "app"], "export inventory-app-1"),
  ])
  func selectsInventoryWhenExplicitFileIsMalformedOrServiceWasRemoved(
    _ command: [String], _ selected: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("malformed.yaml", "services: [unterminated\n")
    try fixture.write("compose.yaml", "name: inventory\nservices: {replacement: {image: alpine}}\n")
    for flags in [["-p", "inventory", "-f", "malformed.yaml"], []] {
      let result = try fixture.invoke(flags + command)
      #expect(result.status == 0, Comment(rawValue: result.text))
      #expect(result.text.contains(selected), Comment(rawValue: result.text))
      #expect(!result.text.contains("inventory-sibling-1"))
      #expect(!result.text.contains("other-app-1"))
    }
  }

  private static let resolutionCommands: [([String], Int32, String)] = [
    (["ps", "-qa", "obsolete"], 0, "inventory-obsolete-1"),
    (["logs", "--no-log-prefix", "obsolete"], 0, "logs inventory-obsolete-1"),
    (
      [
        "events", "--json", "--since", "2026-01-01T00:00:00Z",
        "--until", "2026-01-02T00:00:00Z", "obsolete",
      ], 0, #""id":"inventory-obsolete-1""#
    ),
    (["wait", "obsolete"], 23, "container \"inventory-obsolete-1\" exited with status code 23"),
  ]

  @Test(arguments: resolutionCommands)
  func namedInventoryCommandsFallBackForMalformedDiscovery(
    _ command: [String], _ status: Int32, _ output: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: [unterminated\n")

    let unnamed = try fixture.invoke(command)
    #expect(unnamed.status == 1 && unnamed.text.contains("Invalid Compose YAML"))

    let explicitName = try fixture.invoke(["-p", "inventory"] + command, projectName: "other")
    #expect(explicitName.status == status && explicitName.text.contains(output))
    #expect(!explicitName.text.contains("falling back to label-based mode"))
    #expect(!explicitName.text.contains("other-obsolete-1"))

    let environmentName = try fixture.invoke(command, projectName: "inventory")
    #expect(environmentName.status == status && environmentName.text.contains(output))
    #expect(environmentName.text.contains("falling back to label-based mode"))

    try fixture.write(".env", "COMPOSE_PROJECT_NAME=inventory\n")
    let dotenvName = try fixture.invoke(command)
    #expect(dotenvName.status == status && dotenvName.text.contains(output))
    #expect(dotenvName.text.contains("falling back to label-based mode"))

    for flags in [["-f", "compose.yaml"], ["-p", "inventory", "-f", "compose.yaml"]] {
      let explicitFile = try fixture.invoke(flags + command)
      #expect(explicitFile.status == 1 && explicitFile.text.contains("Invalid Compose YAML"))
      #expect(!explicitFile.text.contains(output))
    }
    try fixture.write(".env", "COMPOSE_PROJECT_NAME=inventory\nCOMPOSE_FILE=compose.yaml\n")
    let dotenvFile = try fixture.invoke(command)
    #expect(dotenvFile.status == 1 && dotenvFile.text.contains("Invalid Compose YAML"))
    #expect(!dotenvFile.text.contains(output))

    try fixture.write(".env", "COMPOSE_PROJECT_NAME=inventory\nBAD='unterminated\n")
    for flags in [[], ["-p", "inventory"]] {
      let invalidDotenv = try fixture.invoke(flags + command, projectName: "inventory")
      #expect(invalidDotenv.status == 1 && invalidDotenv.text.contains("unterminated quoted value"))
      #expect(!invalidDotenv.text.contains(output))
      #expect(!invalidDotenv.text.contains("falling back to label-based mode"))
    }

    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(".env"))
    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("compose.yaml"))
    let withoutDefinition = try fixture.invoke(command, projectName: "inventory")
    #expect(withoutDefinition.status == status && withoutDefinition.text.contains(output))
    #expect(!withoutDefinition.text.contains("falling back to label-based mode"))
  }

  @Test(arguments: resolutionCommands)
  func missingServicesFallBackOnlyForCommandsAndNamesThatAllowIt(
    _ command: [String], _ status: Int32, _ output: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "name: inventory\nservices: {replacement: {image: alpine}}\n")

    for flags in [[], ["-p", "inventory", "-f", "compose.yaml"]] {
      let strict = try fixture.invoke(flags + command)
      #expect(strict.status == 1 && strict.text.contains("no such service: obsolete"))
      #expect(!strict.text.contains(output))
    }

    let waits = command.first == "wait"
    for flags in [[], ["-f", "compose.yaml"]] {
      let configured = try fixture.invoke(flags + command, projectName: "inventory")
      #expect(configured.status == (waits ? 1 : status))
      #expect(configured.text.contains(waits ? "no such service: obsolete" : output))
      #expect(!configured.text.contains("falling back to label-based mode"))
    }

    try fixture.write(".env", "COMPOSE_PROJECT_NAME=inventory\nCOMPOSE_FILE=compose.yaml\n")
    for flags in [[], ["-p", "inventory"]] {
      let configured = try fixture.invoke(flags + command)
      #expect(configured.status == (waits ? 1 : status))
      #expect(configured.text.contains(waits ? "no such service: obsolete" : output))
      #expect(!configured.text.contains("falling back to label-based mode"))
    }

    try fixture.write(
      "compose.yaml",
      """
      services: {replacement: {image: alpine}}
      jobs: {obsolete: {image: alpine, profiles: [local], triggers: {manual: true}}}
      """)
    let job = try fixture.invoke(command)
    #expect(job.status == 1 && job.text.contains("job obsolete can only be triggered"))
    #expect(!job.text.contains(output))
  }

  @Test(arguments: resolutionCommands)
  func inventorySelectorsValidateModelPatternsAndFilterLiteralLabels(
    _ command: [String], _ status: Int32, _ output: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: inventory
      services:
        app: {image: alpine}
        sibling: {image: alpine}
        obsolete: {image: alpine, profiles: [ops]}
      jobs:
        migration: {image: alpine, depends_on: [sibling], triggers: {manual: true}}
      """)
    let prefix = Array(command.dropLast())
    let waits = command.first == "wait"

    for pattern in ["app*", "ap?", "a[ps]p", #"a\pp"#] {
      let single = try fixture.invoke(prefix + [pattern])
      if waits {
        let error =
          pattern.contains("\\") ? "no such service: \(pattern)" : "no containers for project"
        #expect(single.status == 1 && single.text.contains(error))
      } else {
        #expect(single.status == 0 && single.text.isEmpty)
      }
    }

    for pattern in ["obs*", "nonesuch*", "app["] {
      let mixed = try fixture.invoke(prefix + ["obsolete", pattern])
      if pattern == "obs*" || waits {
        #expect(mixed.status == status && mixed.text.contains(output))
        #expect(!mixed.text.contains("inventory-app"))
      } else {
        #expect(mixed.status == 1 && mixed.text.contains("no such service: \(pattern)"))
      }
    }

    let disabled = try fixture.invoke(prefix + ["obs*"])
    let disabledError = waits ? "no containers for project" : "no such service: obs*"
    #expect(disabled.status == 1 && disabled.text.contains(disabledError))
    let active = try fixture.invoke(["--profile", "ops"] + prefix + ["obs*"])
    if waits {
      #expect(active.status == 1 && active.text.contains("no containers for project"))
    } else {
      #expect(active.status == 0 && active.text.isEmpty)
    }

    let flagOnly = try fixture.invoke(["-p", "inventory"] + prefix + ["nonesuch*", "obsolete"])
    let envFallback = try fixture.invoke(
      prefix + ["nonesuch*", "obsolete"], projectName: "inventory")
    for result in [flagOnly, envFallback] {
      #expect(result.status == status && result.text.contains(output))
      #expect(!result.text.contains("falling back to label-based mode"))
      #expect(!result.text.contains("inventory-app"))
      #expect(!result.text.contains("other-obsolete"))
    }
  }

  @Test(arguments: resolutionCommands)
  func inventorySelectorsValidateTheConfiguredAndSelectedProfileGraphs(
    _ command: [String], _ status: Int32, _ output: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    let selectors = command + ["app*"]

    try fixture.write(
      "compose.yaml",
      """
      name: inventory
      services:
        app: {image: alpine, depends_on: [obsolete]}
        obsolete: {image: alpine, profiles: [ops]}
      """)
    let invalid = try fixture.invoke(selectors)
    #expect(invalid.status == 1 && invalid.text.contains("service app depends on"))
    let fallback = try fixture.invoke(selectors, projectName: "inventory")
    #expect(fallback.status == status && fallback.text.contains(output))
    #expect(fallback.text.contains("falling back to label-based mode"))

    try fixture.write(
      "compose.yaml",
      """
      name: inventory
      services:
        app: {image: alpine}
        obsolete: {image: alpine, profiles: [ops]}
        sibling: {image: alpine, profiles: [ops], depends_on: [absent]}
      """)
    let unselected = try fixture.invoke(selectors)
    #expect(unselected.status == status && unselected.text.contains(output))
    #expect(!unselected.text.contains("inventory-app"))
    #expect(!unselected.text.contains("inventory-sibling"))

    try fixture.write(
      "compose.yaml",
      """
      name: inventory
      services:
        app: {image: alpine}
        obsolete: {image: alpine, profiles: [ops], depends_on: [sibling]}
        sibling: {image: alpine, profiles: [reports]}
      """)
    let selected = try fixture.invoke(selectors)
    if command.first == "wait" {
      #expect(selected.status == status && selected.text.contains(output))
    } else {
      #expect(selected.status == 1 && selected.text.contains("no such service: sibling"))
    }
    let named = try fixture.invoke(selectors, projectName: "inventory")
    #expect(named.status == status && named.text.contains(output))
    #expect(!named.text.contains("falling back to label-based mode"))
  }

  @Test func namedInventoryCommandsKeepTheValidModelAndUseTheInitialDotenv() throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: {app: {image: alpine}}\n")
    let inventory = ["ps", "-qa", "--orphans=false"]
    let configured = try fixture.invoke(inventory, projectName: "inventory")
    #expect(configured.status == 0)
    #expect(configured.text.split(separator: "\n") == ["inventory-app-1", "inventory-app-3"])

    try fixture.write("compose.yaml", "services: [unterminated\n")
    let child = fixture.directory.appendingPathComponent("child")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
    let command = ["ps", "-qa", "obsolete"]

    try fixture.write(".env", "COMPOSE_PROJECT_NAME=inventory\n")
    let parentName = try fixture.invoke(command, directory: child)
    #expect(parentName.status == 1 && parentName.text.contains("Invalid Compose YAML"))

    try fixture.write(".env", "BAD='unterminated\n")
    let parentError = try fixture.invoke(command, directory: child, projectName: "inventory")
    #expect(parentError.status == 0 && parentError.text.contains("inventory-obsolete-1"))
    #expect(parentError.text.contains("falling back to label-based mode"))
    #expect(parentError.text.contains("unterminated quoted value"))
  }

  private static let targetedCommands: [(String, [String], String)] = [
    ("stop", [], "container stop inventory-app-1"),
    ("down", [], "container delete inventory-app-1"),
    ("kill", [], "container kill inventory-app-1"),
    ("pause", [], "pause inventory-app-1"),
    ("unpause", [], "unpause inventory-app-1"),
    ("rm", ["-s", "-f"], "container delete inventory-app-1"),
  ]

  @Test(arguments: targetedCommands)
  func targetedLifecycleFallsBackForRemovedServices(
    _ command: String, _ flags: [String], _ action: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "name: inventory\nservices: {replacement: {image: alpine}}\n")
    if command == "unpause" {
      for project in ["inventory", "other"] {
        let paused = try fixture.invoke(["-p", project, "pause", "app"])
        try #require(paused.status == 0, Comment(rawValue: paused.text))
      }
    }

    let args = ["--dry-run", command] + flags + ["app"]
    for nameFlags in [[], ["-p", "inventory", "-f", "compose.yaml"]] {
      let strict = try fixture.invoke(nameFlags + args)
      #expect(strict.status == 1 && strict.text.contains("no such service: app"))
      #expect(!strict.text.contains(action))
    }

    for nameFlags in [[], ["-f", "compose.yaml"]] {
      let result = try fixture.invoke(nameFlags + args, projectName: "inventory")
      #expect(result.status == 0 && result.text.contains(action), Comment(rawValue: result.text))
      #expect(!result.text.contains("falling back to label-based mode"))
      #expect(!result.text.contains("inventory-sibling-1"))
      #expect(!result.text.contains("other-app-1"))
    }

    try fixture.write(".env", "COMPOSE_FILE=compose.yaml\n")
    let named = try fixture.invoke(["-p", "inventory"] + args, projectName: "other")
    #expect(named.status == 0 && named.text.contains(action), Comment(rawValue: named.text))
    #expect(!named.text.contains("other-app-1"))
  }

  @Test(arguments: targetedCommands)
  func targetedLifecycleFallsBackOnlyForMalformedDiscoveredFiles(
    _ command: String, _ flags: [String], _ action: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: [unterminated\n")
    if command == "unpause" {
      let paused = try fixture.invoke(["-p", "inventory", "pause", "app"])
      try #require(paused.status == 0, Comment(rawValue: paused.text))
    }

    let args = ["--dry-run", command] + flags + ["app"]
    let unnamed = try fixture.invoke(args)
    #expect(unnamed.status == 1 && unnamed.text.contains("Invalid Compose YAML"))
    #expect(!unnamed.text.contains(action))

    let environment = try fixture.invoke(args, projectName: "inventory")
    #expect(environment.status == 0 && environment.text.contains(action))
    #expect(environment.text.contains("falling back to label-based mode"))
    #expect(!environment.text.contains("other-app-1"))

    let named = try fixture.invoke(["-p", "inventory"] + args, projectName: "other")
    #expect(named.status == 0 && named.text.contains(action))
    #expect(!named.text.contains("falling back to label-based mode"))
    #expect(!named.text.contains("other-app-1"))

    let flagFile = try fixture.invoke(["-f", "compose.yaml"] + args, projectName: "inventory")
    #expect(flagFile.status == 1 && flagFile.text.contains("Invalid Compose YAML"))
    #expect(!flagFile.text.contains(action))
    try fixture.write(".env", "COMPOSE_PROJECT_NAME=inventory\nCOMPOSE_FILE=compose.yaml\n")
    let dotenvFile = try fixture.invoke(args)
    #expect(dotenvFile.status == 1 && dotenvFile.text.contains("Invalid Compose YAML"))
    #expect(!dotenvFile.text.contains(action))
  }

  @Test(arguments: targetedCommands)
  func targetedLifecycleLeavesUnmatchedInventoryAlone(
    _ command: String, _ flags: [String], _ action: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: {replacement: {image: alpine}}\n")
    let args = ["--dry-run", command] + flags + ["absent"]
    let result = try fixture.invoke(args, projectName: "inventory")
    #expect(result.status == 0, Comment(rawValue: result.text))
    #expect(!result.text.contains("[dry-run]"))

    try fixture.write(
      "compose.yaml",
      """
      services: {replacement: {image: alpine}}
      jobs: {absent: {image: alpine, profiles: [local], triggers: {manual: true}}}
      """)
    let job = try fixture.invoke(args, projectName: "inventory")
    #expect(job.status == 1 && job.text.contains("job absent can only be triggered"))
    #expect(!job.text.contains(action))
  }

  @Test(arguments: targetedCommands)
  func unscopedLifecycleKeepsTheModelOrUsesLabelInventory(
    _ command: String, _ flags: [String], _ action: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "name: inventory\nservices: {app: {image: alpine}}\n")
    if command == "unpause" {
      for project in ["inventory", "other"] {
        let seed = try fixture.invoke(["-p", project, "pause"])
        try #require(seed.status == 0, Comment(rawValue: seed.text))
      }
    }

    let args = ["--dry-run", command] + flags
    let sibling = action.replacingOccurrences(of: "inventory-app-1", with: "inventory-sibling-1")
    let warning = "falling back to label-based mode"

    let configured = try fixture.invoke(args, projectName: "inventory")
    #expect(configured.status == 0 && configured.text.contains(action))
    #expect(!configured.text.contains(sibling))
    #expect(!configured.text.contains(warning))

    let flagOnly = try fixture.invoke(["-p", "inventory"] + args, projectName: "other")
    #expect(
      flagOnly.status == 0 && flagOnly.text.contains(action) && flagOnly.text.contains(sibling))
    #expect(!flagOnly.text.contains(warning))
    #expect(!flagOnly.text.contains("other-app-1"))

    try fixture.write("compose.yaml", "services: [unterminated\n")
    let unnamed = try fixture.invoke(args)
    #expect(unnamed.status == 1 && unnamed.text.contains("Invalid Compose YAML"))
    #expect(!unnamed.text.contains(action))

    let named = try fixture.invoke(args, projectName: "inventory")
    #expect(named.status == 0 && named.text.contains(action) && named.text.contains(sibling))
    #expect(named.text.contains(warning))
    #expect(!named.text.contains("other-app-1"))

    let emptyFile = try fixture.invoke(args, projectName: "inventory", composeFile: "")
    #expect(emptyFile.status == 0 && emptyFile.text.contains(action))
    #expect(emptyFile.text.contains(warning))

    let explicitFlag = try fixture.invoke(["-f", "compose.yaml"] + args, projectName: "inventory")
    let explicitEnv = try fixture.invoke(
      args, projectName: "inventory", composeFile: "compose.yaml")
    let explicitBoth = try fixture.invoke(["-p", "inventory", "-f", "compose.yaml"] + args)
    for rejected in [explicitFlag, explicitEnv, explicitBoth] {
      #expect(rejected.status == 1 && rejected.text.contains("Invalid Compose YAML"))
      #expect(!rejected.text.contains(action) && !rejected.text.contains(warning))
    }
  }

  private static let resolutionActions: [(String, [String], String, String)] = [
    ("volumes", ["-q"], "inventory-app-volume", "inventory-sibling-volume"),
    ("start", [], "container start inventory-app-3", "container start inventory-obsolete-1"),
    ("restart", [], "container start inventory-app-3", "container start inventory-obsolete-1"),
  ]

  @Test(arguments: resolutionActions)
  func volumesStartAndRestartKeepValidUnscopedResolution(
    _ command: String, _ flags: [String], _ selected: String, _ removed: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "name: inventory\nservices: {app: {image: alpine}}\n")
    let args = ["--dry-run", command] + flags
    let warning = "falling back to label-based mode"

    let configured = try fixture.invoke(args, projectName: "inventory")
    #expect(configured.status == 0 && configured.text.contains(selected))
    #expect(configured.text.contains(removed) == (command == "volumes"))
    #expect(!configured.text.contains(warning))

    let named = try fixture.invoke(["-p", "inventory"] + args, projectName: "other")
    #expect(named.status == 0 && named.text.contains(selected) && named.text.contains(removed))
    #expect(!named.text.contains(warning) && !named.text.contains("other-"))

    try fixture.write("compose.yaml", "services: [unterminated\n")
    let fallback = try fixture.invoke(args, projectName: "inventory")
    #expect(
      fallback.status == 0 && fallback.text.contains(selected) && fallback.text.contains(removed))
    #expect(fallback.text.contains(warning) && !fallback.text.contains("other-"))

    let explicit = try fixture.invoke(args, projectName: "inventory", composeFile: "compose.yaml")
    #expect(explicit.status == 1 && explicit.text.contains("Invalid Compose YAML"))
    #expect(!explicit.text.contains(selected) && !explicit.text.contains(warning))

    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("compose.yaml"))
    let fileless = try fixture.invoke(args, projectName: "inventory")
    #expect(
      fileless.status == 0 && fileless.text.contains(selected) && fileless.text.contains(removed))
    #expect(!fileless.text.contains(warning) && !fileless.text.contains("other-"))
  }

  @Test(arguments: ["volumes", "start", "restart"])
  func volumesStartAndRestartResolveRemovedSelectors(
    _ command: String
  ) throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    if command == "volumes" {
      try fixture.write("compose.yaml", "name: inventory\nservices: {sibling: {image: alpine}}\n")
      let selected = try fixture.invoke(["volumes", "-q", "sibling"], projectName: "inventory")
      #expect(selected.status == 0)
      #expect(selected.text.split(separator: "\n") == ["inventory-sibling-volume"])
    }

    try fixture.write("compose.yaml", "name: inventory\nservices: {app: {image: alpine}}\n")
    let target = command == "volumes" ? "sibling" : "obsolete"
    let flags = command == "volumes" ? ["-q"] : []
    let output =
      command == "volumes" ? "inventory-sibling-volume" : "container start inventory-obsolete-1"
    let prefix = ["--dry-run", command] + flags
    let args = prefix + [target]
    let warning = "falling back to label-based mode"

    for strict in [[], ["-p", "inventory", "-f", "compose.yaml"]] {
      let result = try fixture.invoke(strict + args)
      #expect(result.status == 1 && result.text.contains("no such service"))
      #expect(!result.text.contains(output))
    }

    for file in [[], ["-f", "compose.yaml"]] {
      let result = try fixture.invoke(file + args, projectName: "inventory")
      if command == "restart" {
        #expect(result.status == 1 && result.text.contains("no such service"))
      } else {
        #expect(result.status == 0 && result.text.contains(output))
      }
      #expect(!result.text.contains(warning))
      #expect(!result.text.contains("other-") && !result.text.contains("inventory-app"))
    }

    let environmentFile = try fixture.invoke(
      ["-p", "inventory"] + args, projectName: "other", composeFile: "compose.yaml")
    if command == "restart" {
      #expect(environmentFile.status == 1 && environmentFile.text.contains("no such service"))
    } else {
      #expect(environmentFile.status == 0 && environmentFile.text.contains(output))
    }
    #expect(!environmentFile.text.contains(warning))
    #expect(!environmentFile.text.contains("other-"))

    let flagOnly = try fixture.invoke(["-p", "inventory"] + args, projectName: "other")
    #expect(flagOnly.status == 0 && flagOnly.text.contains(output))
    #expect(!flagOnly.text.contains("other-") && !flagOnly.text.contains(warning))

    try fixture.write("compose.yaml", "services: [unterminated\n")
    let fallback = try fixture.invoke(args, projectName: "inventory")
    #expect(fallback.status == 0 && fallback.text.contains(output))
    #expect(fallback.text.contains(warning))
    #expect(!fallback.text.contains("other-") && !fallback.text.contains("inventory-app"))
    let unmatched = try fixture.invoke(prefix + ["absent"], projectName: "inventory")
    #expect(unmatched.status == (command == "volumes" ? 0 : 1))
    #expect(!unmatched.text.contains(output) && !unmatched.text.contains("other-absent-1"))
  }

  @Test func modelValidationAndLabelLookupUseDifferentProjectNameRules() throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    let mixed = "In.VENtory"
    let stop = ["--dry-run", "stop"]
    let volumes = ["volumes", "-q"]
    let warning = "falling back to label-based mode"
    try fixture.write("compose.yaml", "name: \(mixed)\nservices: {app: {image: alpine}}\n")

    let model = try fixture.invoke(stop)
    #expect(model.status == 0 && model.text.contains("container stop inventory-app-1"))
    #expect(!model.text.contains("in.ventory-app-1") && !model.text.contains("In.VENtory-app-1"))

    for args in [stop, volumes] {
      let strictEnv = try fixture.invoke(["-f", "compose.yaml"] + args, projectName: mixed)
      let strictFlag = try fixture.invoke(["-p", mixed, "-f", "compose.yaml"] + args)
      for rejected in [strictEnv, strictFlag] {
        #expect(rejected.status == 1 && rejected.text.contains("invalid project name"))
        #expect(!rejected.text.contains(warning))
      }
    }

    let namedStop = try fixture.invoke(["-p", mixed] + stop)
    #expect(namedStop.status == 0 && namedStop.text.contains("container stop in.ventory-app-1"))
    #expect(
      !namedStop.text.contains("inventory-app-1") && !namedStop.text.contains("In.VENtory-app-1"))
    #expect(!namedStop.text.contains(warning))

    let namedVolumes = try fixture.invoke(["-p", mixed] + volumes)
    #expect(namedVolumes.status == 0)
    #expect(namedVolumes.text.split(separator: "\n") == ["In.VENtory-app-volume"])

    let fallbackStop = try fixture.invoke(stop, projectName: mixed)
    #expect(
      fallbackStop.status == 0 && fallbackStop.text.contains("container stop in.ventory-app-1"))
    #expect(fallbackStop.text.contains(warning))
    #expect(
      !fallbackStop.text.contains("inventory-app-1")
        && !fallbackStop.text.contains("In.VENtory-app-1"))

    let fallbackVolumes = try fixture.invoke(volumes, projectName: mixed)
    #expect(fallbackVolumes.status == 0 && fallbackVolumes.text.contains(warning))
    #expect(fallbackVolumes.text.contains("In.VENtory-app-volume"))
    #expect(!fallbackVolumes.text.contains("in.ventory-app-volume"))
  }

  @Test func inheritsDotenvFromDiscoveredDirectoryWithAnExplicitProjectName() throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: [unterminated\n")
    let subdirectory = fixture.directory.appendingPathComponent("child")
    try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
    let result = try fixture.invoke(
      ["-p", "inventory", "exec", "-T", "-e", "CHANNEL", "app", "true"], directory: subdirectory)
    #expect(result.status == 0 && result.text.contains("CHANNEL=fixture"))
  }

  @Test func respectsNamePrecedenceAndRequiresDiscoveryWithoutAName() throws {
    let fixture = try InventoryOperationsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: [unterminated\n")
    let command = ["export", "app"]
    let named = try fixture.invoke(command, projectName: "inventory")
    #expect(named.status == 0 && named.text.contains("export inventory-app-1"))
    let overridden = try fixture.invoke(["-p", "other"] + command, projectName: "inventory")
    #expect(overridden.status == 0 && overridden.text.contains("export other-app-1"))
    let unnamed = try fixture.invoke(command)
    #expect(unnamed.status != 0 && unnamed.text.contains("compose.yaml"))
    let lifecycle = try fixture.invoke(["-p", "inventory", "-f", "compose.yaml", "ps"])
    #expect(lifecycle.status != 0 && lifecycle.text.contains("compose.yaml"))
  }
}

private struct InventoryOperationsFixture {
  let directory: URL
  let executable: URL

  init() throws {
    executable = try composeExecutable()
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    do {
      try write(".env", "CHANNEL=fixture\n")
      try write("container", Self.backend)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("container").path
      )
    } catch {
      remove()
      throw error
    }
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: directory.appendingPathComponent(path))
  }

  func invoke(
    _ args: [String], directory cwd: URL? = nil, projectName: String? = nil,
    composeFile: String? = nil
  ) throws -> (
    status: Int32, text: String
  ) {
    var environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path, "TMPDIR": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "COMPOSE_PROGRESS": "plain",
      "DOCKER_HOST": "unix:///dev/null/compose-inventory-test.sock",
    ]
    environment["COMPOSE_PROJECT_NAME"] = projectName
    environment["COMPOSE_FILE"] = composeFile
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    process.arguments = ["-e", "alarm 5; exec @ARGV", executable.path] + args
    process.currentDirectoryURL = cwd ?? directory
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  private static let backend = #"""
    #!/bin/sh
    set -eu
    for last do :; done
    case "$1" in
      list)
        printf '['
        comma=
        port=18080
        for record in inventory:app:1:running inventory:app:3:stopped inventory:sibling:1:running inventory:obsolete:1:stopped other:app:1:running other:obsolete:1:stopped other:absent:1:running in.ventory:app:1:running In.VENtory:app:1:running; do
          IFS=: read -r project service index state <<EOF
    $record
    EOF
          printf '%s{"id":"%s-%s-%s","status":{"state":"%s","exitCode":23,"startedDate":"2026-01-01T00:00:00Z"},"configuration":{"creationDate":"2026-01-01T00:00:00Z","image":{"descriptor":{"digest":"sha256:fixture"}},"labels":{"com.docker.compose.project":"%s","com.docker.compose.service":"%s","com.docker.compose.config-hash":"fixture","com.docker.compose.container-number":"%s"},"mounts":[{"type":{"volume":{"name":"%s-%s-volume"}},"destination":"/data","options":["ro"]}],"publishedPorts":[{"containerPort":80,"hostPort":%d,"hostAddress":"127.0.0.1","proto":"tcp"}]}}' \
            "$comma" "$project" "$service" "$index" "$state" "$project" "$service" "$index" "$project" "$service" "$port"
          port=$((port + 1))
          comma=,
        done
        printf ']\n'
        ;;
      exec)
        case "$2" in
          --interactive) printf '%s\n' "$@" ;;
          *) printf '%s\n' 2 'PID PPID USER COMMAND' "1 0 root $2" ;;
        esac
        ;;
      stats) printf '[{"id":"%s","numProcesses":1}]\n' "$last" ;;
      logs|export) printf '%s %s\n' "$1" "$last" ;;
      volume)
        printf '['
        comma=
        for record in inventory:app inventory:sibling other:app in.ventory:app In.VENtory:app; do
          IFS=: read -r project service <<EOF
    $record
    EOF
          printf '%s{"id":"%s-%s-volume","configuration":{"labels":{"com.docker.compose.project":"%s","com.docker.compose.volume":"%s"}}}' \
            "$comma" "$project" "$service" "$project" "$service"
          comma=,
        done
        printf ']\n'
        ;;
      image|network) printf '[]\n' ;;
      kill) : ;;
      *) printf 'unexpected backend operation: %s\n' "$*" >&2; exit 97 ;;
    esac
    """#
}
