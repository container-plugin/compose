import CommandProcess
import Darwin
import Foundation
import Synchronization
import Yams

private enum FixtureSource: String {
  case docker = "--upstream"
  case loader = "--loader"
  case specification = "--spec"
  case inline = "--inline"

  var project: String {
    switch self {
    case .docker: "docker/compose"
    case .loader, .inline: "compose-spec/compose-go"
    case .specification: "compose-spec/compose-spec"
    }
  }

  var revision: String {
    switch self {
    case .docker: "051fa5e1c71ba3e3e97d99b890c2620ef40b4f0c"
    case .loader, .inline: "24017bbea108de82082eaf7957341bc2c2c776cc"
    case .specification: "2109aa20513b6aa60c40c994b7b1496911734187"
    }
  }

  var paths: [String] {
    switch self {
    case .docker: ["internal/e2e/testdata", "internal/e2e/fixtures"]
    case .loader: ["cli/testdata", "loader/testdata"]
    case .specification: ["*.md"]
    case .inline:
      ["cli", "loader", "paths", "schema", "transform", "types", "validation"].map {
        "\($0)/*_test.go"
      } + ["override/merge*_test.go"]
    }
  }
}

private struct ComparisonError: Error, CustomStringConvertible {
  let description: String

  init(_ description: String) {
    self.description = description
  }
}

private struct Command: Sendable {
  let executable: URL
  var arguments: [String] = []
  var version = ""
}

private struct Transcript {
  let status: Int32
  let reason: Process.TerminationReason
  let stdout: Data
  let stderr: String

  var diagnostic: String {
    let output = String(decoding: stdout, as: UTF8.self)
    return [stderr, output]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
  }

  var succeeded: Bool {
    reason == .exit && status == 0
  }
}

private final class Interruption: Sendable {
  let number = Mutex<Int32?>(nil)

  func check() throws {
    if number.withLock({ $0 != nil }) { throw CancellationError() }
  }
}

private struct Runner: Sendable {
  let environment: [String: String]
  let jobs: Int
  let interruption: Interruption

  func run(
    _ command: Command, _ arguments: [String], in directory: URL, capturingIn capture: URL,
    label: String, timeout: TimeInterval = 15
  ) throws -> Transcript {
    try interruption.check()
    let stdout = capture.appendingPathComponent(label + ".stdout")
    let stderr = capture.appendingPathComponent(label + ".stderr")
    let process = Process()
    process.executableURL = command.executable
    process.arguments = command.arguments + arguments
    process.currentDirectoryURL = directory
    process.environment = environment.merging(["PWD": directory.path]) { _, cwd in cwd }
    let output = try captureFile(stdout)
    defer { try? output.close() }
    let diagnostics = try captureFile(stderr)
    defer { try? diagnostics.close() }
    let group = try ProcessGroup(process, output: output, errors: diagnostics)
    defer { group.stop() }
    let deadline = DispatchTime.now() + timeout
    let finished = DispatchSemaphore(value: 0)
    let source = DispatchSource.makeProcessSource(
      identifier: group.pid, eventMask: .exit, queue: .global())
    source.setEventHandler { finished.signal() }
    source.activate()
    defer { source.cancel() }
    while true {
      try interruption.check()
      if let exit = try group.pollExit() {
        return Transcript(
          status: exit.status, reason: exit.reason,
          stdout: try Data(contentsOf: stdout),
          stderr: try String(contentsOf: stderr, encoding: .utf8)
        )
      }
      guard DispatchTime.now() < deadline else {
        throw ComparisonError("\(label) command timed out")
      }
      _ = finished.wait(timeout: min(deadline, .now() + .milliseconds(100)))
    }
  }

  private func captureFile(_ url: URL) throws -> FileHandle {
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
      throw ComparisonError("cannot create \(url.lastPathComponent)")
    }
    return try FileHandle(forWritingTo: url)
  }
}

private enum Expectation: Sendable {
  case valid
  case rejected(String)
  case reference
}

private struct Scenario: Sendable {
  let name: String
  let directory: URL
  var options: [String] = []
  var configOptions: [String] = []
  var services: [String] = []
  var expected = Expectation.valid
  var networkControl: String?
}

private let resourceListings = [
  "--services", "--images", "--networks", "--volumes", "--profiles", "--models",
]

private enum Check: Sendable {
  case config([String])
  case yaml([String])
  case project([String])
  case bake

  var arguments: [String] {
    switch self {
    case .config(let flags): ["config", "--format", "json"] + flags
    case .yaml(let flags): ["config"] + flags
    case .project(let flags): flags + ["config", "--format", "json"]
    case .bake: ["build", "--print"]
    }
  }
}

private enum Output {
  private static let yamlResolver = Swift.Result {
    try Resolver.default.removing(.timestamp)
      .replacing(.bool, with: #"^(?:true|True|TRUE|false|False|FALSE)\z"#)
  }

  case rendered(Data, privateSecret: Bool)
  case noBuild
  case rejected(String)
  case failed(String)

  init(_ run: Transcript, fixtureRoots: [String], flags: [String], version: String) {
    let modelOnly = flags.contains("--no-interpolate")
    if run.succeeded {
      if flags.contains("--quiet") {
        self =
          run.stdout.isEmpty
          ? .rendered(run.stdout, privateSecret: false) : .failed("quiet validation printed output")
        return
      }
      if flags.contains("--environment") {
        // Docker's CLI transport and macOS Foundation inject process-specific values.
        let injected = [
          "DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND", "DOCKER_CLI_PLUGIN_SOCKET",
          "__CF_USER_TEXT_ENCODING",
        ]
        let lines = String(decoding: run.stdout, as: UTF8.self).split(
          separator: "\n", omittingEmptySubsequences: false
        ).filter { line in !injected.contains { line.hasPrefix($0 + "=") } }
        self = .rendered(Data(lines.joined(separator: "\n").utf8), privateSecret: false)
        return
      }
      if flags.contains("--print") && run.stdout.isEmpty {
        self = .noBuild
        return
      }
      if flags.contains(where: resourceListings.contains) {
        let lines = String(decoding: run.stdout, as: UTF8.self).split(
          separator: "\n", omittingEmptySubsequences: false)
        self = .rendered(Data(lines.sorted().joined(separator: "\n").utf8), privateSecret: false)
        return
      }
      if flags.contains("--hash") {
        let lines = String(decoding: run.stdout, as: UTF8.self).split(separator: "\n")
        guard lines.allSatisfy({ $0.wholeMatch(of: #/[a-zA-Z0-9_.-]+ [a-f0-9]{64}/#) != nil })
        else {
          self = .failed("invalid hash output")
          return
        }
        self = .rendered(run.stdout, privateSecret: false)
        return
      }
      do {
        let object: Any?
        if flags.contains("config"), !flags.contains("--format") {
          object = try Yams.load(
            yaml: String(decoding: run.stdout, as: UTF8.self), Self.yamlResolver.get())
        } else {
          object = try JSONSerialization.jsonObject(with: run.stdout)
        }
        guard var project = object as? [String: Any], JSONSerialization.isValidJSONObject(project)
        else {
          self = .failed("expected a project mapping with string keys")
          return
        }
        if flags.contains("--print") {
          try Self.normalizeBake(&project, version: version)
        } else if !flags.contains("--variables"), !(project["services"] is [String: Any]),
          !(modelOnly && project["name"] is String)
        {
          self = .failed("config output is missing the Compose project")
          return
        }
        var privateSecret = false
        if modelOnly, var secrets = project["secrets"] as? [String: [String: Any]] {
          for key in secrets.keys where secrets[key]?["x-#value"] != nil {
            secrets[key]?["x-#value"] = nil
            privateSecret = true
          }
          project["secrets"] = secrets
        }
        self = .rendered(
          try JSONSerialization.data(
            withJSONObject: Self.normalizePaths(in: project, roots: fixtureRoots),
            options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]),
          privateSecret: privateSecret)
      } catch {
        self = .failed("invalid command output: \(error)\n\(run.diagnostic)")
      }
    } else if run.reason != .exit {
      self = .failed("command terminated by signal \(run.status)\n\(run.diagnostic)")
    } else {
      let crashIndicators = [
        "panic:", "fatal error:", "signal:", "stack dump:", "segmentation fault",
      ]
      let stderr = run.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
      if run.status == 1, run.stdout.isEmpty, !stderr.isEmpty,
        !crashIndicators.contains(where: stderr.lowercased().contains)
      {
        self = .rejected(stderr)
      } else {
        self = .failed("unexpected exit \(run.status)\n\(run.diagnostic)")
      }
    }
  }

  private static func normalizeBake(_ plan: inout [String: Any], version: String) throws {
    guard var groups = plan["group"] as? [String: [String: Any]],
      let names = groups["default"]?["targets"] as? [String],
      var targets = plan["target"] as? [String: [String: Any]],
      !names.isEmpty, names.allSatisfy({ targets[$0] != nil })
    else { throw ComparisonError("missing Bake targets") }
    groups["default"]?["targets"] = names.sorted()
    plan["group"] = groups
    for (key, target) in targets {
      guard var labels = target["labels"] as? [String: String],
        labels["com.docker.compose.version"] == version
      else { throw ComparisonError("unexpected Compose version label in \(key)") }
      labels["com.docker.compose.version"] = "<version>"
      targets[key]?["labels"] = labels
      if let limits = target["ulimits"] as? [String] {
        targets[key]?["ulimits"] = limits.sorted()
      }
    }
    plan["target"] = targets
  }

  private static func normalizePaths(in value: Any, roots: [String]) -> Any {
    if let object = value as? [String: Any] {
      return object.mapValues { normalizePaths(in: $0, roots: roots) }
    }
    if let array = value as? [Any] {
      return array.map { normalizePaths(in: $0, roots: roots) }
    }
    if let path = value as? String,
      let root = roots.first(where: { path == $0 || path.hasPrefix($0 + "/") })
    {
      return "<fixtures>" + path.dropFirst(root.count)
    }
    return value
  }

  var description: String {
    switch self {
    case .rendered(let data, _): return String(decoding: data, as: UTF8.self)
    case .noBuild: return "no build plan"
    case .rejected(let message): return "rejected (exit 1)\n" + message
    case .failed(let message): return message
    }
  }

  func misreadsNamedNetwork(flags: [String]) -> Bool {
    switch self {
    case .rejected(let message):
      return message
        == #"service "x-foo" refers to undefined network #extensions: invalid compose project"#
    case .rendered(let data, false) where flags.contains("--no-consistency"):
      guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        root["networks"] == nil,
        let services = root["services"] as? [String: [String: Any]],
        let networks = services["x-foo"]?["networks"] as? [String: [String: Any]]
      else { return false }
      return networks.count == 1 && networks["#extensions"]?.isEmpty == true
    default: return false
    }
  }
}

private enum Status: String, CaseIterable, Sendable {
  case match
  case noBuild = "no-build"
  case bothReject = "both-reject"
  case protectedSecret = "secret-omitted"
  case namedNetwork = "named-network"
  case different
  case dockerReject = "docker-reject"
  case swiftReject = "swift-reject"
  case error

  var passed: Bool {
    switch self {
    case .match, .noBuild, .bothReject, .protectedSecret, .namedNetwork: true
    case .different, .dockerReject, .swiftReject, .error: false
    }
  }
}

private struct Result: Sendable {
  let status: Status
  var detail = ""
}

// Compose Go's TestXService declares x-network as a user-defined key. Docker v5.8.1
// instead looks for a network named #extensions when it decodes the service.
private func matchesNamedNetworkControl(_ control: Output, _ actual: Output, flags: [String])
  -> Bool
{
  switch (control, actual) {
  case (.noBuild, .noBuild): return true
  case (.rendered(let docker, false), .rendered(let swift, false)):
    if flags.contains("--hash") {
      return docker
        == Data("x-foo 115a7c6bcad7d0f0fcb7a923374f3faab19a2d60eda5df5837a6dc81972b36bc\n".utf8)
        && swift
          == Data("x-foo 346088cfd2f1d70aeff5004bd3b98437c317ce45f1f0d20b5eb7339351cb8b0f\n".utf8)
    }
    let expected = String(decoding: docker, as: UTF8.self)
      .replacingOccurrences(of: "test-network", with: "x-network")
    return Data(expected.utf8) == swift
  default: return false
  }
}

private func compare(
  _ scenario: Scenario, runner: Runner, docker: Command, compose: Command, working: URL,
  projectName: String, fixtureRoots: [String], check: Check
) throws -> Result {
  try FileManager.default.createDirectory(at: working, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: working) }
  let flags = check.arguments + scenario.configOptions
  let arguments = ["-p", projectName] + scenario.options + flags + scenario.services
  // Docker stores the numeric version core in Bake labels, even for prerelease builds.
  let dockerLabel = String(docker.version.prefix { $0 != "-" && $0 != "+" })
  let reference = Output(
    try runner.run(
      docker, arguments, in: scenario.directory, capturingIn: working, label: "docker"),
    fixtureRoots: fixtureRoots, flags: flags, version: dockerLabel)
  let actual = Output(
    try runner.run(
      compose, arguments, in: scenario.directory, capturingIn: working, label: "swift"),
    fixtureRoots: fixtureRoots, flags: flags, version: compose.version)

  let transcripts = "Docker Compose\n\(reference.description)\nSwift Compose\n\(actual.description)"
  if let control = scenario.networkControl, reference.misreadsNamedNetwork(flags: flags) {
    let comparison = Output(
      try runner.run(
        docker, ["-p", projectName, "-f", control] + flags, in: scenario.directory,
        capturingIn: working, label: "network-control"),
      fixtureRoots: fixtureRoots, flags: flags, version: dockerLabel)
    guard matchesNamedNetworkControl(comparison, actual, flags: flags) else {
      return Result(
        status: .error, detail: "\(transcripts)\nNetwork control\n\(comparison.description)")
    }
    return Result(status: .namedNetwork)
  }
  switch (scenario.expected, reference, actual) {
  case (.reference, .noBuild, .noBuild):
    return Result(status: .noBuild)
  case (.rejected(let marker), .rejected(let first), .rejected(let second)):
    if first.contains(marker), second.contains(marker) {
      return Result(status: .bothReject)
    }
    return Result(status: .error, detail: "expected rejection mentioning \(marker)\n\(transcripts)")
  case (.reference, .rejected, .rejected):
    return Result(status: .bothReject)
  case (_, _, .rendered(_, privateSecret: true)):
    return Result(status: .error, detail: "Swift Compose exposed a resolved secret in x-#value")
  case (.valid, .rendered(let first, let exposed), .rendered(let second, _)),
    (.reference, .rendered(let first, let exposed), .rendered(let second, _)):
    if first == second { return Result(status: exposed ? .protectedSecret : .match) }
    let dockerJSON = working.appendingPathComponent("docker.json")
    let swiftJSON = working.appendingPathComponent("swift.json")
    try (first + Data([0x0A])).write(to: dockerJSON)
    try (second + Data([0x0A])).write(to: swiftJSON)
    let diff = try runner.run(
      Command(executable: URL(fileURLWithPath: "/usr/bin/diff")),
      ["-u", "-L", "Docker Compose", "-L", "Swift Compose", dockerJSON.path, swiftJSON.path],
      in: working, capturingIn: working, label: "diff")
    let detail = diff.reason == .exit && diff.status == 1 ? diff.diagnostic : transcripts
    return Result(status: .different, detail: detail)
  case (_, .rejected, .rendered), (_, .rejected, .noBuild):
    return Result(status: .dockerReject, detail: transcripts)
  case (_, .rendered, .rejected), (_, .noBuild, .rejected):
    return Result(status: .swiftReject, detail: transcripts)
  case (_, .noBuild, .rendered), (_, .rendered, .noBuild):
    return Result(status: .different, detail: transcripts)
  default:
    return Result(status: .error, detail: transcripts)
  }
}

private func localScenarios(fixtures: URL, into root: URL) throws -> [Scenario] {
  let files = FileManager.default
  let rejectedCases = [
    ("undefined-dependency", "missing_database"),
    ("unknown-property", "unsupported_fixture_property"),
    ("optional-undefined", "absent"),
    ("job-name", "backup"),
    ("job-dependency", "missing_job"),
    ("job-extends-service", "service_only"),
    ("job-manual", "manual"),
    ("depends-on-job", "cannot depend on job"),
    ("additional-context", "missing_base"),
    ("config-sources", "configs.message"),
    ("secret-source", "secrets.token"),
    ("mount-target", "/scratch"),
    ("tmpfs-target", "/cache"),
    ("watch-target", "develop.watch"),
    ("cpu-limits", "deploy.resources.limits.cpus"),
    ("memory-reservation", "deploy.resources.reservations.memory"),
  ]
  let fixturePaths =
    [
      "project/compose.yaml", "project/.env.example", "project/alternate.env",
      "project/overrides/compose.yaml", "include/compose.yaml", "include/component/compose.yaml",
      "extends/compose.yaml", "extends/role.yaml", "project/empty.env", "validation/compose.yaml",
      "jobs/compose.yaml", "jobs/backup.yaml", "digests/compose.yaml", "selection/compose.yaml",
      "volumes/compose.yaml", "volumes/component/compose.yaml",
      "environment/compose.yaml", "environment/defaults.env", "environment/component/compose.yaml",
      "environment/component/app.env", "environment/component/app.labels",
    ] + rejectedCases.map { "rejected/\($0.0).yaml" }
  for path in fixturePaths {
    let relative = path == "project/.env.example" ? "project/.env" : path
    let destination = root.appendingPathComponent(relative)
    try files.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.copyItem(at: fixtures.appendingPathComponent(path), to: destination)
  }

  let project = root.appendingPathComponent("project")
  let environment = root.appendingPathComponent("environment")
  let selection = root.appendingPathComponent("selection")
  let rejected = root.appendingPathComponent("rejected")
  let digests = ["--lock-image-digests", "--resolve-image-digests"].flatMap { mode in
    [[mode], [mode, "--no-interpolate"]].map { flags in
      Scenario(
        name: flags.joined(separator: " "), directory: root.appendingPathComponent("digests"),
        configOptions: flags)
    }
  }
  return [
    Scenario(name: "discovery, relative paths, and dotenv", directory: project),
    Scenario(
      name: "explicit dotenv file", directory: project, options: ["--env-file", "alternate.env"]),
    Scenario(
      name: "null device preserves explicit values", directory: project,
      options: ["--env-file", "alternate.env", "--env-file", "/dev/null"]),
    Scenario(
      name: "override merge", directory: project,
      options: ["-f", "compose.yaml", "-f", "overrides/compose.yaml"]),
    Scenario(
      name: "explicit project directory", directory: root,
      options: ["--project-directory", "project", "-f", "project/compose.yaml"]),
    Scenario(
      name: "enabled profile", directory: project, options: ["--profile", "observability"]),
    Scenario(name: "service activates profile", directory: project, services: ["metrics"]),
    Scenario(name: "only one fixed name selected", directory: selection, services: ["first"]),
    Scenario(
      name: "conflicting dependency names", directory: selection, services: ["both"],
      expected: .rejected("container name")),
    Scenario(
      name: "selected dependency cycle", directory: selection, options: ["--profile", "loop"],
      services: ["loop-a"], expected: .rejected("dependency cycle")),
    Scenario(
      name: "unchecked dependency cycle", directory: selection,
      configOptions: ["--no-consistency"], services: ["loop-a"]),
    Scenario(
      name: "optional dependency in an inactive profile",
      directory: root.appendingPathComponent("validation"),
      services: ["web"]),
    Scenario(name: "local include", directory: root.appendingPathComponent("include")),
    Scenario(name: "environment and label files in an include", directory: environment),
    Scenario(
      name: "unresolved file declarations", directory: environment,
      configOptions: ["--no-interpolate"]),
    Scenario(
      name: "file inheritance with relative paths", directory: environment,
      configOptions: ["--no-env-resolution", "--no-path-resolution"]),
    Scenario(
      name: "bare variables without normalization", directory: environment,
      configOptions: ["--no-normalize", "--no-env-resolution"]),
    Scenario(
      name: "local volume devices and labels", directory: root.appendingPathComponent("volumes")),
    Scenario(
      name: "unresolved volume devices", directory: root.appendingPathComponent("volumes"),
      configOptions: ["--no-path-resolution"]),
    Scenario(name: "external extends", directory: root.appendingPathComponent("extends")),
    Scenario(name: "job inheritance and triggers", directory: root.appendingPathComponent("jobs")),
    Scenario(name: "compatible declarations", directory: root.appendingPathComponent("validation")),
    Scenario(
      name: "required interpolation", directory: project, options: ["--env-file", "empty.env"],
      expected: .rejected("COMPARE_TAG")),
  ]
    + digests
    + rejectedCases.map { name, marker in
      Scenario(
        name: name, directory: rejected, options: ["-f", "\(name).yaml"],
        expected: .rejected(marker))
    }
}

private func exampleScenarios(_ source: FixtureSource, root: URL) throws -> [Scenario] {
  let files = FileManager.default
  let markdown = source == .specification
  let filenames = try files.subpathsOfDirectory(atPath: root.path).sorted().filter {
    markdown
      ? $0.hasSuffix(".md") && !["spec.md", "head.md"].contains($0) : $0.hasSuffix("_test.go")
  }
  let fence = #/(?ms)^```(?:yaml|yml)[ \t]*\n(?<yaml>.*?)^```/#
  let literal = #/`(?<yaml>[^`]*)`/#
  let pair = #/assertMergeYaml\(t,\s*`(?<base>[^`]*)`,\s*`(?<overlay>[^`]*)`/#
  var scenarios: [Scenario] = []
  func append(_ name: String, documents: [String]) throws {
    for yaml in documents {
      guard !yaml.contains("oci://") else { return }
      if yaml.contains("include:") || yaml.contains("extends:") {
        let remote = ["http://", "https://", "git@", "git://", "github.com/"]
        if remote.contains(where: yaml.contains) { return }
      }
    }
    let fixture = root.appendingPathComponent("example-\(scenarios.count)")
    try files.createDirectory(at: fixture, withIntermediateDirectories: false)
    var options = [String]()
    for (index, yaml) in documents.enumerated() {
      let file = index == 0 ? "compose.yaml" : "override.yaml"
      try yaml.trimmingCharacters(in: .whitespacesAndNewlines).write(
        to: fixture.appendingPathComponent(file), atomically: true, encoding: .utf8)
      options += ["-f", file]
    }
    var scenario = Scenario(name: name, directory: fixture, options: options, expected: .reference)
    if source == .inline, documents.count == 1, documents[0].hasPrefix("name: 'test-x-service'\n") {
      let control = "network-control.yaml"
      try documents[0].replacingOccurrences(of: "x-network", with: "test-network").write(
        to: fixture.appendingPathComponent(control), atomically: true, encoding: .utf8)
      scenario.networkControl = control
    }
    scenarios.append(scenario)
  }
  for filename in filenames {
    let contents = try String(contentsOf: root.appendingPathComponent(filename), encoding: .utf8)
    if filename.hasPrefix("override/") {
      for (index, match) in contents.matches(of: pair).enumerated() {
        try append(
          "\(filename) merge \(index + 1)",
          documents: [String(match.output.base), String(match.output.overlay)])
      }
      continue
    }
    for (index, match) in contents.matches(of: markdown ? fence : literal).enumerated() {
      let yaml = match.output.yaml.trimmingCharacters(in: .whitespacesAndNewlines)
      guard yaml.contains(#/(?m)^(?:services|jobs):/#) else { continue }
      try append("\(filename) example \(index + 1)", documents: [yaml])
    }
  }
  return scenarios
}

private func upstreamScenarios(
  _ source: FixtureSource, checkout: URL, root: URL, runner: Runner
) throws -> [Scenario] {
  let files = FileManager.default
  let git = Command(executable: URL(fileURLWithPath: "/usr/bin/git"))
  let archive = root.appendingPathComponent("testdata.tar")
  let export = try runner.run(
    git,
    [
      "-C", checkout.path, "archive", "--format=tar", "--output=\(archive.path)",
      source.revision,
    ] + source.paths,
    in: root, capturingIn: root, label: "git-archive")
  guard export.succeeded else {
    throw ComparisonError(
      "cannot export \(source.project) fixtures at \(source.revision)\n\(export.diagnostic)")
  }
  let unpack = try runner.run(
    Command(executable: URL(fileURLWithPath: "/usr/bin/tar")), ["-xf", archive.path],
    in: root, capturingIn: root, label: "tar")
  guard unpack.succeeded else {
    throw ComparisonError("cannot unpack \(source.project) fixtures\n\(unpack.diagnostic)")
  }
  if source == .specification || source == .inline {
    return try exampleScenarios(source, root: root)
  }
  return try source.paths.flatMap { path -> [Scenario] in
    let directory = root.appendingPathComponent(path)
    return try files.subpathsOfDirectory(atPath: directory.path).sorted().compactMap { file in
      guard file.hasSuffix(".yaml") || file.hasSuffix(".yml") else { return nil }
      let url = directory.appendingPathComponent(file)
      if path == "internal/e2e/fixtures" {
        let yaml = try String(contentsOf: url, encoding: .utf8)
        guard yaml.contains(#/(?m)^(?:services|jobs):/#) else { return nil }
      }
      return Scenario(
        name: "\(path)/\(file)", directory: url.deletingLastPathComponent(),
        options: ["-f", url.lastPathComponent], expected: .reference)
    }
  }
}

private func executable(named name: String, path: String) -> URL? {
  path.split(separator: ":").lazy
    .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent(name) }
    .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

private func runComparisons(_ interruption: Interruption) throws -> Bool {
  let files = FileManager.default
  var arguments = Array(CommandLine.arguments.dropFirst())
  if arguments == ["--docker-revision"] {
    print(FixtureSource.docker.revision)
    return true
  }
  let loadingFlags = [
    "--no-interpolate", "--no-normalize", "--no-env-resolution", "--no-path-resolution",
    "--no-consistency",
  ]
  let flagModes = loadingFlags.map { Check.config([$0]) }
  let yaml = [Check.yaml([])] + loadingFlags.map { Check.yaml([$0]) }
  let listings = resourceListings.map { Check.config([$0]) }
  let hashes = [Check.config(["--hash", "*"])]
  let extra: [Check] = [
    .config(["--variables"]), .config(["--environment"]), .config(["--quiet"]),
    .project(["--profile", "*"]), .project(["--all-resources"]), .project(["--compatibility"]),
    .bake,
  ]
  let modes: [String: [Check]] = [
    "--modes": flagModes, "--hashes": hashes, "--listings": listings,
    "--extra": extra, "--yaml": yaml,
    "--all": [.config([])] + flagModes + hashes + listings + extra + yaml,
  ]
  let mode = arguments.last.flatMap { modes[$0] }
  if mode != nil { arguments.removeLast() }
  let host = ProcessInfo.processInfo.environment
  let jobs: Int
  if let limit = host["COMPOSE_COMPARE_JOBS"] {
    guard let count = Int(limit), count > 0 else {
      throw ComparisonError("COMPOSE_COMPARE_JOBS must be a positive integer")
    }
    jobs = count
  } else {
    jobs = ProcessInfo.processInfo.activeProcessorCount
  }
  let home = files.homeDirectoryForCurrentUser
  guard let binary = arguments.first, !binary.hasPrefix("-"),
    (arguments.count == 1 && mode == nil)
      || ((2...3).contains(arguments.count) && FixtureSource(rawValue: arguments[1]) != nil)
  else {
    throw ComparisonError(
      "usage: scripts/compare.sh COMPOSE_BINARY [--upstream|--loader|--spec|--inline [CHECKOUT] [--modes|--hashes|--listings|--extra|--yaml|--all]]"
    )
  }
  let binaryURL = URL(fileURLWithPath: binary).standardizedFileURL
  guard files.isExecutableFile(atPath: binaryURL.path) else {
    throw ComparisonError("compose binary is not executable: \(binaryURL.path)")
  }
  let path = host["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
  guard let dockerExecutable = executable(named: "docker", path: path) else {
    throw ComparisonError("Docker CLI with the Compose plugin is required")
  }
  let scratch = host["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
  let temp = (scratch ?? files.temporaryDirectory).resolvingSymlinksInPath()
    .appendingPathComponent("compose-compare-\(UUID().uuidString)", isDirectory: true)
  try files.createDirectory(at: temp, withIntermediateDirectories: false)
  defer { try? files.removeItem(at: temp) }
  // macOS tools can spell the same temporary path with or without /private.
  guard let physicalPath = realpath(temp.path, nil) else {
    throw ComparisonError("cannot resolve the comparison directory")
  }
  let fixtureRoots = [String(cString: physicalPath), temp.path]
  free(physicalPath)
  let cleanHome = temp.appendingPathComponent("home")
  let config = temp.appendingPathComponent("docker")
  for directory in [cleanHome, config] {
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
  }
  let dockerHome =
    host["DOCKER_CONFIG"].map { URL(fileURLWithPath: $0) }
    ?? home.appendingPathComponent(".docker")
  let pluginPaths =
    [
      dockerHome.appendingPathComponent("cli-plugins").path,
      dockerExecutable.resolvingSymlinksInPath().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("cli-plugins").path,
    ]
    + [executable(named: "docker-compose", path: path)?.deletingLastPathComponent().path]
    .compactMap { $0 }
  let dockerConfig = try JSONSerialization.data(withJSONObject: ["cliPluginsExtraDirs": pluginPaths]
  )
  try dockerConfig.write(to: config.appendingPathComponent("config.json"))
  let runner = Runner(
    environment: [
      "HOME": cleanHome.path,
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "TMPDIR": temp.path,
      "LC_ALL": "C",
      "DOCKER_CONFIG": config.path,
      // macOS temporary directory paths can exceed the Unix socket path limit.
      "DOCKER_HOST": "unix:///dev/null/compose-test.sock",
    ], jobs: jobs, interruption: interruption)
  func identify(_ command: Command, label: String) throws -> Command {
    let result = try runner.run(
      command, ["version", "--short"], in: temp, capturingIn: temp, label: label)
    guard result.succeeded, !result.stdout.isEmpty else {
      throw ComparisonError("\(label) is unavailable\n\(result.diagnostic)")
    }
    var identified = command
    identified.version = String(decoding: result.stdout, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return identified
  }
  let docker = try identify(
    Command(executable: dockerExecutable, arguments: ["compose"]), label: "docker-compose")
  let compose = try identify(Command(executable: binaryURL), label: "compose")
  print("Docker Compose v\(docker.version), Apple Container Compose v\(compose.version)")

  let upstream = arguments.count > 1
  let scenarios: [Scenario]
  if upstream, let source = FixtureSource(rawValue: arguments[1]) {
    let checkout =
      arguments.count == 3
      ? URL(fileURLWithPath: arguments[2])
      : home.appendingPathComponent("Projects/github.com/\(source.project)")
    scenarios = try upstreamScenarios(source, checkout: checkout, root: temp, runner: runner)
    print("\(source.project) fixtures at \(source.revision)")
  } else {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    scenarios = try localScenarios(
      fixtures: repository.appendingPathComponent("Tests/Fixtures/Comparison"),
      into: temp.appendingPathComponent("fixtures"))
  }
  guard !scenarios.isEmpty else { throw ComparisonError("no comparison fixtures found") }
  var passed = true
  for check in mode ?? (upstream ? [.config([])] : [.config([]), .yaml([])]) {
    print(check.arguments.joined(separator: " "))
    let success = try compareAll(
      scenarios, runner: runner, docker: docker, compose: compose, temp: temp,
      upstream: upstream, fixtureRoots: fixtureRoots, check: check)
    passed = passed && success
  }
  return passed
}

private func compareAll(
  _ scenarios: [Scenario], runner: Runner, docker: Command, compose: Command, temp: URL,
  upstream: Bool, fixtureRoots: [String], check: Check
) throws -> Bool {
  let results = Mutex([Int: Result]())
  let failure = Mutex<ComparisonError?>(nil)
  let workers = min(runner.jobs, scenarios.count)
  DispatchQueue.concurrentPerform(iterations: workers) { worker in
    for index in stride(from: worker, to: scenarios.count, by: workers) {
      if failure.withLock({ $0 != nil }) { return }
      let result: Result
      do {
        result = try compare(
          scenarios[index], runner: runner, docker: docker, compose: compose,
          working: temp.appendingPathComponent(
            "case-\(check.arguments.joined(separator: "-"))-\(index)"),
          projectName: upstream ? "testproj" : "comparison", fixtureRoots: fixtureRoots,
          check: check)
      } catch {
        failure.withLock { $0 = $0 ?? ComparisonError("\(scenarios[index].name): \(error)") }
        return
      }
      results.withLock { $0[index] = result }
    }
  }

  if let error = failure.withLock({ $0 }) { throw error }
  var counts: [Status: Int] = [:]
  for (index, scenario) in scenarios.enumerated() {
    let result =
      results.withLock { $0[index] }
      ?? Result(status: .error, detail: "comparison produced no result")
    counts[result.status, default: 0] += 1
    if !upstream || !result.status.passed || result.status == .protectedSecret
      || result.status == .namedNetwork
    {
      print("\(result.status.rawValue)\t\(scenario.name)")
      if !result.detail.isEmpty {
        let detail = fixtureRoots.reduce(result.detail) {
          $0.replacingOccurrences(of: $1, with: "<fixtures>")
        }
        print(detail)
      }
    }
  }
  let summary = Status.allCases.map { "\($0.rawValue)=\(counts[$0, default: 0])" }
  print("\(scenarios.count) cases: " + summary.joined(separator: ", "))
  if counts[.bothReject] == scenarios.count {
    print("Every input was rejected by both CLIs. Check the command and options.")
    return false
  }
  return Status.allCases.allSatisfy { $0.passed || counts[$0, default: 0] == 0 }
}

private func main() -> Int32 {
  let interruption = Interruption()
  let queue = DispatchQueue(label: "compose.compare.signals")
  let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
    let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
    let registered = DispatchSemaphore(value: 0)
    source.setRegistrationHandler { registered.signal() }
    source.setEventHandler { interruption.number.withLock { $0 = $0 ?? number } }
    source.activate()
    registered.wait()
    return (source, signal(number, { _ in }))
  }
  let result = Swift.Result { try runComparisons(interruption) }
  for (source, _) in signals { source.cancel() }
  queue.sync {}
  for (source, previous) in signals { signal(Int32(source.handle), previous) }
  if let number = interruption.number.withLock({ $0 }) { return 128 + number }
  switch result {
  case .success(let passed): return passed ? 0 : 1
  case .failure(let error):
    FileHandle.standardError.write(Data("compare: \(error)\n".utf8))
    return 1
  }
}

exit(main())
