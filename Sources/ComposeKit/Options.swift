import Foundation

struct Options: Sendable {
  struct ProjectFilter: Sendable {
    let key: String
    let name: String

    init?(_ value: String) throws {
      guard !value.isEmpty else { return nil }
      let fields = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard fields.count == 2 else {
        throw ComposeError(
          "invalid argument \(TemplatePrintf.quoted(value)) for \"--filter\" flag: bad format of filter (expected name=value)"
        )
      }
      key = fields[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      name = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  var command: String
  var arguments: [String] = []
  var flags: [String: [String]] = [:]
  var progressMode: ProgressMode = .auto
  var parallelLimit = -1
  var scaleReplicas: [String: Int] = [:]
  var runLabels: [String: String] = [:]
  var projectFilters: [ProjectFilter] = []
  var showUsage = false
  var watchPruneService: String?
  var localEnvironment: ProjectLoader.LocalEnvironment?
  var dryRunSourceDirectory: URL?
  var removeOrphansByDefault = false

  func nested(_ command: String, arguments: [String] = [], flags: [String: [String]]) -> Options {
    Options(
      command: command, arguments: arguments, flags: flags,
      progressMode: progressMode, parallelLimit: parallelLimit)
  }

  mutating func applyLegacyProjectOptions() throws {
    if let workdir = value("legacy-workdir"), !workdir.isEmpty {
      guard value("project-directory")?.isEmpty != false else {
        throw ComposeError("--workdir and --project-directory cannot be combined")
      }
      flags["project-directory"] = [workdir]
    }
  }

  var legacyWarnings: [String] {
    var messages: [String] = []
    if value("legacy-workdir")?.isEmpty == false {
      messages.append("--workdir is deprecated at root level. Use --project-directory.")
    }
    if has("no-ansi") {
      messages.append("--no-ansi is deprecated. Use --ansi never.")
    }
    if has("legacy-build-progress"), !has("ssh") {
      messages.append("--progress is a global flag. Use container compose --progress MODE build.")
    }
    if has("legacy-yes") {
      messages.append("--y is deprecated. Use --yes.")
    }
    if has("legacy-volumes") {
      messages.append("--volume is deprecated. Use --volumes.")
    }
    if command == "pull" {
      for flag in ["no-parallel", "legacy-parallel"] where specified(flag) {
        let spelling = flag == "legacy-parallel" ? "parallel" : flag
        messages.append("--\(spelling) is deprecated and will be ignored.")
      }
    }
    if specified("ignore-push-failures") {
      messages.append(
        "--ignore-push-failures is deprecated. Use --ignore-missing to skip missing images.")
    }
    return messages
  }

  mutating func loadEnvironmentControls(_ environment: [String: String], progress: String?) throws {
    let explicitANSI = value("ansi")
    if has("no-ansi"), let explicitANSI, explicitANSI != "auto" {
      throw ComposeError(
        #"cannot specify DEPRECATED "--no-ansi" and "--ansi". Please use only "--ansi""#)
    }
    let ansi =
      explicitANSI.map { has("no-ansi") ? "never" : $0 } ?? environment["COMPOSE_ANSI"]
      ?? (has("no-ansi") ? "never" : "auto")
    flags["ansi"] = [["always", "never"].contains(ansi) ? ansi : "auto"]
    let explicitProgress = value("progress")
    guard let mode = ProgressMode(option: explicitProgress ?? progress)
    else {
      throw ComposeError(
        explicitProgress == nil
          ? "COMPOSE_PROGRESS must be auto, plain, tty, json, quiet, or none"
          : "unsupported --progress value")
    }
    switch (mode, ansi) {
    case (.tty, "never"):
      throw ComposeError("can't use --progress tty while ANSI support is disabled")
    case (.plain, "always"):
      throw ComposeError("can't use --progress plain while ANSI support is forced")
    default: break
    }
    try loadParallelLimit(environment)
    progressMode = mode == .auto && ansi == "never" ? .plain : mode
    if command == "up", !has("menu"), !has("menu=false"),
      let menu = environment["COMPOSE_MENU"], !composeEnvironmentFlag(menu)
    {
      flags["menu=false"] = ["true"]
    }
    removeOrphansByDefault =
      ["up", "create", "run", "down", "kill"].contains(command)
      && composeEnvironmentFlag(environment["COMPOSE_REMOVE_ORPHANS"])
  }

  private mutating func loadParallelLimit(_ environment: [String: String]) throws {
    guard !has("parallel"), let raw = environment["COMPOSE_PARALLEL_LIMIT"] else { return }
    guard let limit = Int(raw) else {
      throw ComposeError("COMPOSE_PARALLEL_LIMIT must be an integer")
    }
    parallelLimit = limit
  }

  func parseScaleOverrides(_ specifiers: [String]) throws -> [String: Int] {
    func error(_ specifier: String, _ reason: String? = nil) -> ComposeError {
      if command == "scale" {
        return ComposeError(
          "invalid scale specifier: " + (reason.map { $0 + ": " } ?? "") + specifier)
      }
      return ComposeError(
        "invalid --scale option \(TemplatePrintf.quoted(specifier)): \(reason ?? "expected SERVICE=REPLICAS")"
      )
    }

    var replicas: [String: Int] = [:]
    for specifier in specifiers {
      let parts = specifier.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
        throw error(specifier)
      }
      guard let count = Int(parts[1]) else {
        throw error(specifier, "replica count must be an integer")
      }
      guard count >= 0 else {
        throw error(specifier, "replica count must be a non-negative integer")
      }
      replicas[String(parts[0])] = count
    }
    return replicas
  }

  func has(_ key: String) -> Bool { flags[key] != nil }
  func specified(_ key: String) -> Bool { has(key) || has(key + "=false") }
  func seconds(_ key: String) -> Int? { value(key).flatMap(Int.init) }
  func value(_ key: String) -> String? { flags[key]?.last }
  func values(_ key: String) -> [String] { flags[key] ?? [] }
}

func composeEnvironmentFlag(_ value: String?) -> Bool {
  guard let value else { return false }
  let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  return normalized == "y" || parseComposeBoolean(normalized) == true
}

func parseComposeBoolean(_ value: String) -> Bool? {
  switch value {
  case "1", "t", "T", "true", "TRUE", "True": true
  case "0", "f", "F", "false", "FALSE", "False": false
  default: nil
  }
}
