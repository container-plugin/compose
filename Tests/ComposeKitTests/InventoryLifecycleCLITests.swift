import Foundation
import Testing

@testable import ComposeKit

struct InventoryLifecycleCLITests {
  @Test func targetedStartUsesOnlyTheSelectedInventoryClosure() throws {
    let inventory = [
      record("web", dependencies: "cache:service_started:false"),
      record("web", index: 2, dependencies: "peer:service_started:false"),
      record("cache", dependencies: ",:service_started:true,db:service_started:false,"),
      record("db"),
      record("peer", dependencies: "removed:service_started:false"),
    ]
    let result = try preview(["start", "web"], inventory: inventory)
    #expect(result.status == 0, Comment(rawValue: result.output))
    #expect(result.actions("start") == ["db-1", "cache-1", "web-1", "web-2"])
  }

  @Test func targetedStartRejectsARequiredDependencyOutsideProjectInventory() throws {
    let inventory = [
      record("web", dependencies: "db:service_started:false"),
      record("db", oneOff: true),
      record("db", index: 2, project: "foreign"),
    ]
    let result = try preview(["start", "web"], inventory: inventory)
    #expect(result.status != 0)
    #expect(result.output.contains("db"))
    #expect(result.actions("start").isEmpty)
  }

  @Test(arguments: [false, true])
  func targetedRestartUsesInventoryRestartFlags(_ noDependencies: Bool) throws {
    let inventory = [
      record("db", dependencies: "removed:service_healthy:true"),
      record("legacy", dependencies: "db"),
      record("older", dependencies: "db:service_started"),
      record("web", dependencies: "db:service_started:false,db:service_started:true"),
      record("off", dependencies: "db:service_started:false"),
      record("malformed", dependencies: "db:service_started:invalid"),
      record("extra", dependencies: "db:service_started:true:extra"),
      record("empty", dependencies: ""),
    ]
    let arguments = ["restart"] + (noDependencies ? ["--no-deps"] : []) + ["db"]
    let result = try preview(arguments, inventory: inventory)
    #expect(result.status == 0, Comment(rawValue: result.output))
    #expect(
      Set(result.actions("start"))
        == (noDependencies ? ["db-1"] : ["db-1", "legacy-1", "older-1", "web-1"]))
  }

  @Test func scopedDownTeardownUsesInventoryDependenciesInReverseOrder() throws {
    let inventory = [
      record("app", dependencies: "store:service_started:false,removed:service_started:true"),
      record("store"),
      record("unrelated"),
    ]
    let result = try preview(["down", "store"], inventory: inventory)
    #expect(result.status == 0, Comment(rawValue: result.output))
    #expect(result.actions("delete") == ["app-1", "store-1"])
  }

  private static let lifecycleCommands: [[String]] = [
    ["stop"], ["down"], ["down", "--remove-orphans"], ["kill"], ["kill", "--remove-orphans"],
    ["pause"], ["unpause"], ["rm", "-sf"],
  ]

  @Test(arguments: lifecycleCommands)
  func targetedLifecycleValidatesModelPatternsAndKeepsLiteralTargets(_ command: [String]) throws {
    let name = try #require(command.first)
    let inventory = lifecycleInventory()
    let seed = name == "unpause"
    let action = name == "down" || name == "rm" ? "delete" : name
    let retainsHook = name != "down"

    let single = try preview(
      command + ["we*"], inventory: inventory, model: lifecycleModel, seed: seed)
    #expect(single.status == (name == "down" ? 1 : 0), Comment(rawValue: single.output))
    #expect(single.actions(action).isEmpty)

    let mixed = try preview(
      command + ["web", "wor*"], inventory: inventory, model: lifecycleModel, seed: seed)
    #expect(mixed.status == (name == "down" ? 1 : 0), Comment(rawValue: mixed.output))
    #expect(mixed.actions(action) == (name == "down" ? [] : ["web-1"]))
    #expect(!mixed.output.contains("worker-1"))
    #expect(!mixed.output.contains("foreign-web"))
    #expect(!mixed.output.contains("unowned-web"))
    #expect(!mixed.output.contains("web-hook"))

    let invalid = try preview(
      command + ["web", "wor["], inventory: inventory, model: lifecycleModel)
    #expect(invalid.status == 1 && invalid.output.contains("no such service: wor["))
    #expect(invalid.actions(action).isEmpty)

    let labels = try preview(command + ["web", "wor*"], inventory: inventory, seed: seed)
    #expect(labels.status == 0, Comment(rawValue: labels.output))
    #expect(Set(labels.actions(action)) == (retainsHook ? ["web-1"] : ["web-1", "web-hook"]))
    #expect(!labels.output.contains("worker-1"))
    #expect(!labels.output.contains("worker-hook"))
    #expect(!labels.output.contains("foreign-web"))
    #expect(!labels.output.contains("unowned-web"))
  }

  @Test(arguments: lifecycleCommands)
  func targetedLifecycleUsesOwnedOneOffsOnlyForApplicableCommands(_ command: [String]) throws {
    let name = try #require(command.first)
    let inventory = lifecycleInventory()
    let action = name == "down" || name == "rm" ? "delete" : name
    let seed = name == "unpause"
    let orphans = command.contains("--remove-orphans")

    for model in [lifecycleModel, nil] {
      let only = try preview(command + ["runonly"], inventory: inventory, model: model, seed: seed)
      #expect(only.status == 0, Comment(rawValue: only.output))
      let includesRun =
        name == "kill" && (model != nil || orphans)
        || name == "down" && model != nil && orphans
      #expect(only.actions(action) == (includesRun ? ["runonly-1-run"] : []))
      #expect(!only.output.contains("foreign-runonly"))

      let mixed = try preview(
        command + ["web", "runonly"], inventory: inventory, model: model, seed: seed)
      #expect(mixed.status == 0, Comment(rawValue: mixed.output))
      var expected: Set<String> = ["web-1"]
      if name == "down" { expected.insert("web-hook") }
      if includesRun { expected.insert("runonly-1-run") }
      #expect(Set(mixed.actions(action)) == expected)
      #expect(!mixed.output.contains("worker-hook"))
      #expect(!mixed.output.contains("foreign-web"))
      #expect(!mixed.output.contains("foreign-runonly"))
      #expect(!mixed.output.contains("unowned-web"))
    }
  }

  private var lifecycleModel: String {
    """
    name: inventory
    services:
      web: {image: alpine}
      worker: {image: alpine}
      runonly: {image: alpine}
    """
  }

  private func lifecycleInventory() -> [Value] {
    [
      record("web", state: "running"),
      record("worker", state: "running"),
      record("runonly", oneOff: true, state: "running"),
      record("web", project: "foreign", id: "foreign-web", state: "running"),
      record("runonly", project: "foreign", oneOff: true, id: "foreign-runonly", state: "running"),
      record("web", id: "unowned-web", state: "running", hasHash: false),
      record("web", oneOff: true, id: "web-hook", state: "running", hook: true),
      record("worker", oneOff: true, id: "worker-hook", state: "running", hook: true),
    ]
  }

  private func record(
    _ service: String, index: Int = 1, dependencies: String? = nil, project: String = "inventory",
    oneOff: Bool = false, id: String? = nil, state: String = "stopped", hasHash: Bool = true,
    hook: Bool = false
  ) -> Value {
    var labels: Object = [
      Label.project: .string(project), Label.service: .string(service),
      Label.number: .string(String(index)), Label.oneOff: oneOff ? "True" : "False",
    ]
    if hasHash { labels[Label.hash] = "fixture" }
    if hook { labels["com.docker.compose.hook"] = "pre_start" }
    if let dependencies { labels[Label.dependencies] = .string(dependencies) }
    var status: Object = ["state": .string(state)]
    var configuration: Object = ["labels": .object(labels), "image": ["reference": "alpine:3"]]
    if state == "running" {
      status["startedDate"] = "2026-01-01T00:00:00Z"
      configuration["creationDate"] = "2026-01-01T00:00:00Z"
      configuration["image"] = [
        "reference": "alpine:3", "descriptor": ["digest": "sha256:fixture"],
      ]
    }
    return [
      "id": .string(id ?? "\(service)-\(index)" + (oneOff ? "-run" : "")),
      "configuration": .object(configuration),
      "status": .object(status),
    ]
  }

  private struct Preview {
    let status: Int32
    let output: String

    func actions(_ command: String) -> [String] {
      let noun = ["pause", "unpause"].contains(command) ? "" : "container "
      let prefix = "[dry-run] \(noun)\(command) "
      return output.split(separator: "\n").compactMap { line in
        guard line.hasPrefix(prefix) else { return nil }
        return line.split(separator: " ").last.map(String.init)
      }
    }
  }

  private func preview(
    _ arguments: [String], inventory: [Value], model: String? = nil, seed: Bool = false
  ) throws -> Preview {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let container = directory.appendingPathComponent("container")
    try """
    #!/bin/sh
    case "$*" in
      'list --all --format json') exec cat inventory.json ;;
      'network list --format json'|'volume list --format json') printf '[]\\n' ;;
      'exec '*|'kill '*) exit 0 ;;
      *) exit 64 ;;
    esac
    """.write(to: container, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: container.path)
    let inventoryFile = directory.appendingPathComponent("inventory.json")
    if let model {
      try Data(model.utf8).write(to: directory.appendingPathComponent("compose.yaml"))
    }
    if seed {
      let owned = inventory.filter { $0["configuration"]["labels"][Label.hash].string != nil }
      try Data(Value.array(owned).json().utf8).write(to: inventoryFile)
      let pause = try invoke(["-p", "inventory", "pause", "web", "worker"], directory: directory)
      try #require(pause.status == 0, Comment(rawValue: pause.output))
    }
    try Data(Value.array(inventory).json().utf8).write(to: inventoryFile)
    let name = model == nil ? ["-p", "inventory"] : []
    return try invoke(["--dry-run"] + name + arguments, directory: directory)
  }

  private func invoke(_ arguments: [String], directory: URL) throws -> Preview {
    let diagnostics = directory.appendingPathComponent("diagnostics")
    try Data().write(to: diagnostics)
    let error = try FileHandle(forWritingTo: diagnostics)
    defer { try? error.close() }
    let process = Process()
    process.executableURL = try composeExecutable()
    process.currentDirectoryURL = directory
    process.arguments = arguments
    process.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "COMPOSE_PROGRESS": "plain",
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = error
    try process.run()
    process.waitUntilExit()
    return try Preview(
      status: process.terminationStatus, output: String(contentsOf: diagnostics, encoding: .utf8))
  }
}
