import Foundation

struct RestartPolicy: Codable {
  enum Condition: String, Codable {
    case always
    case onFailure = "on-failure"
    case unlessStopped = "unless-stopped"
  }

  let condition: Condition
  let attempts: Int
  let delay: Double?
  let window: Double?

  init?(_ config: Value, service: String) throws {
    let deploy = config["deploy"]["restart_policy"]
    let rule = config["restart"].string ?? ""
    let fields = rule.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let mode =
      deploy["condition"].string
      ?? (rule.isEmpty && !deploy.isNull ? "any" : String(fields.first ?? ""))
    let invalid = ComposeError("service \(service): invalid restart policy '\(rule)'")
    var retries = 0
    if fields.count == 2 {
      guard fields[0] == "on-failure", let count = Int(fields[1]), count >= 0 else { throw invalid }
      retries = count
    }
    switch mode {
    case "", "none", "no": return nil
    case "any", "always": condition = .always
    case "unless-stopped": condition = .unlessStopped
    case "on-failure": condition = .onFailure
    default: throw invalid
    }
    attempts = deploy["max_attempts"].int ?? retries
    delay = try deploy.object["delay"].map { try durationSeconds($0, fallback: 0) }
    window = try deploy.object["window"].map { try durationSeconds($0, fallback: 0) }
  }

  var recoversRuntimeInterruption: Bool { condition != .onFailure }

  func nextDelay(after code: Int32?, uptime: Double, retries: inout Int) -> Double? {
    if condition == .onFailure, code == nil || code == 0 { return nil }
    if let window, uptime >= window { retries = 0 }
    guard attempts == 0 || retries < attempts else { return nil }
    // Match Docker's backoff for rapid exits, from 100 ms up to one minute.
    let backoff = min(60, 0.1 * pow(2, Double(min(retries, 10))))
    retries += 1
    return delay ?? backoff
  }
}
