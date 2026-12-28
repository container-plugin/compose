import Darwin
import Foundation

enum ProgressMode: String, Sendable {
  case auto, plain, tty, quiet, json

  init?(option: String?) {
    switch option {
    case nil, "": self = .auto
    case "none": self = .quiet
    case let value?:
      guard let mode = Self(rawValue: value) else { return nil }
      self = mode
    }
  }

  var replacesNativeOutput: Bool { self == .json || self == .quiet }

  var appleProgress: String? {
    switch self {
    case .auto: return nil
    case .plain: return "plain"
    case .tty: return "ansi"
    case .quiet, .json: return "none"
    }
  }

  func rendersTTY(ansi: String?) -> Bool {
    switch self {
    case .tty: return true
    case .auto: return ansi != "never" && isatty(STDERR_FILENO) == 1
    case .plain, .quiet, .json: return false
    }
  }

  func reportError(_ message: String) {
    guard !message.isEmpty else { return }
    if self == .json {
      writeProgressJSON(ProgressDiagnostic(message: message))
    } else {
      warn(message)
    }
  }
}

private struct ProgressDiagnostic: Encodable {
  let error = true
  let message: String
}

enum ProgressResource: Sendable {
  case container(String)
  case network(String)
  case volume(String)
  case image(String)
  case named(String)
  case service(String)
  case job(String)
  case compose

  var id: String {
    switch self {
    case .container(let name): return "Container " + Self.name(name)
    case .network(let name): return "Network " + Self.name(name)
    case .volume(let name): return "Volume " + Self.name(name)
    case .image(let name): return "Image " + Self.name(name)
    case .named(let name): return Self.name(name)
    case .service(let name): return "Service " + Self.name(name)
    case .job(let name): return "Job " + Self.name(name)
    case .compose: return "Compose"
    }
  }

  private static func name(_ value: String) -> String {
    value.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9._:/@-]*/#) == nil ? "<unknown>" : value
  }
}

enum ProgressOperation: Sendable {
  case create, start, stop, remove, kill, pause, unpause, pull, push
  case wait(healthy: Bool)
  case waitForExit
  case watch, rebuild, restart, sync, schedule, cancelSchedule
  case configure, write

  var labels: (working: String, done: String) {
    switch self {
    case .create: return ("Creating", "Created")
    case .start: return ("Starting", "Started")
    case .stop: return ("Stopping", "Stopped")
    case .remove: return ("Removing", "Removed")
    case .kill: return ("Killing", "Killed")
    case .pause: return ("Pausing", "Paused")
    case .unpause: return ("Unpausing", "Unpaused")
    case .pull: return ("Pulling", "Pulled")
    case .configure: return ("Configuring", "Configured")
    case .push: return ("Pushing", "Pushed")
    case .wait(let healthy): return ("Waiting", healthy ? "Healthy" : "Running")
    case .waitForExit: return ("Waiting", "Exited")
    case .watch: return ("Watching", "Watching")
    case .rebuild: return ("Rebuilding", "Rebuilt")
    case .restart: return ("Restarting", "Restarted")
    case .sync: return ("Syncing", "Synced")
    case .schedule: return ("Scheduling", "Scheduled")
    case .cancelSchedule: return ("Removing", "Removed")
    case .write: return ("Writing", "Written")
    }
  }
}

struct ProgressEvent: Encodable {
  enum Status: String, Encodable {
    case working = "Working"
    case done = "Done"
    case warning = "Warning"
    case error = "Error"
  }

  let id: String
  let parentID: String?
  let status: Status
  let text: String
  let details: String?
  let dryRun: Bool?

  enum CodingKeys: String, CodingKey {
    case id, status, text, details
    case parentID = "parent_id"
    case dryRun = "dry-run"
  }

  func colored(_ value: String) -> String {
    let color: Int
    switch status {
    case .working: color = 36
    case .done: color = 32
    case .warning: color = 33
    case .error: color = 31
    }
    return "\u{1B}[\(color)m\(value)\u{1B}[0m"
  }

  func writeLine(terminal: Bool) {
    let line = [parentID, id, terminal ? colored(text) : text, details].compactMap { $0 }
      .joined(separator: " ")
    TerminalProgress.write(line + "\n")
  }
}

func mayContainCredential(name: String, value: String) -> Bool {
  let key = name.lowercased()
  let sensitive = [
    "password", "passwd", "secret", "token", "api_key", "apikey", "private_key", "access_key",
  ]
  return sensitive.contains { key.contains($0) }
    || value.contains("PRIVATE KEY-----") || value.contains("ghp_") || value.contains("github_pat_")
}

func redactDiagnostic(_ message: String, values: [String]) -> String {
  values.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(message) {
    $0.replacingOccurrences(of: $1, with: "[redacted]", options: .literal)
  }
}

func writeProgressJSON(_ value: some Encodable) {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  guard var line = try? encoder.encode(value) else { return }
  line.append(0x0a)
  try? FileHandle.standardError.write(contentsOf: line)
}
