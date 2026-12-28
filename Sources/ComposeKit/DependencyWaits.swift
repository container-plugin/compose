import Foundation
import Synchronization

final class DependencyWaits: Sendable {
  private struct Key: Hashable, Sendable {
    let service: String
    let condition: String

    var description: String { "condition \"\(condition)\" of service \"\(service)\"" }
  }

  private struct Phase {
    var pending: [String: [String]]
    var failure: (any Error)?
  }

  private let engine: Engine
  private let edges: [String: [String: Value]]
  private let required: [Key: Bool]
  private let phase: Mutex<Phase>

  init(engine: Engine, selected: Set<String>, starting: [String: [String]]) {
    self.engine = engine
    var edges: [String: [String: Value]] = [:]
    var required: [Key: Bool] = [:]
    for service in starting.keys {
      let dependencies = engine.project.model["services"][service]["depends_on"].object
      for (name, rule) in dependencies where starting[name] != nil {
        if engine.options.command == "restart" && rule["restart"].bool != true { continue }
        guard selected.contains(name), !engine.project.hasProvider(name) else {
          edges[service, default: [:]][name] = ["condition": "service_started"]
          continue
        }
        edges[service, default: [:]][name] = rule
        guard let condition = rule["condition"].string, condition != "service_started" else {
          continue
        }
        let key = Key(service: name, condition: condition)
        required[key] = required[key] == true || rule["required"].bool != false
      }
    }
    self.edges = edges
    self.required = required
    phase = Mutex(Phase(pending: starting))
  }

  var hasConditions: Bool { !required.isEmpty }

  func prerequisites(of service: String) -> Set<String> {
    Set(edges[service, default: [:]].keys)
  }

  func check() throws {
    try engine.cli.watchCancellation?.check()
    try engine.session.checkForegroundStartup()
    if let error = phase.withLock({ $0.failure }) { throw error }
  }

  private func cancel(_ error: any Error) {
    phase.withLock { $0.failure = $0.failure ?? error }
  }

  private enum Step: Sendable {
    case start(String)
    case observe(Key)
  }

  func start(
    _ services: [String], resources: [String: [LaunchResources]], serial: Bool,
    perform: @escaping @Sendable (String) throws -> Void
  ) throws {
    var steps: [Step] = []
    var starts: [String: Int] = [:]
    var conditions: [Key: Int] = [:]
    let observations = Dictionary(grouping: required.keys, by: \.service)
    for name in services {
      starts[name] = steps.count
      steps.append(.start(name))
      for key in observations[name, default: []].sorted(by: { $0.condition < $1.condition }) {
        conditions[key] = steps.count
        steps.append(.observe(key))
      }
    }
    var order = ParallelOrder(steps.count)
    var finishing: [(index: Int, claims: [LaunchResources])] = []
    for (index, step) in steps.enumerated() {
      switch step {
      case .observe(let key):
        order.observations.insert(index)
        if let start = starts[key.service] { order.require(start, before: index) }
        if key.condition == "service_completed_successfully" {
          finishing.append((index, resources[key.service, default: []]))
        }
      case .start(let name):
        for (dependency, rule) in edges[name, default: [:]] {
          let key = Key(service: dependency, condition: rule["condition"].string ?? "")
          if let before = conditions[key] ?? starts[dependency] {
            order.require(before, before: index)
          }
        }
        for previous in finishing {
          if resources[name, default: []].contains(where: { claim in
            previous.claims.contains(where: claim.conflictsWhileRunning)
          }) {
            order.require(previous.index, before: index)
          }
        }
      }
    }
    _ = try engine.parallelMap(steps, after: order, serial: serial) { [self] step in
      do {
        try check()
        switch step {
        case .observe(let key): try resolve(key)
        case .start(let name):
          try begin(name)
          try perform(name)
        }
      } catch {
        cancel(error)
        throw error
      }
    }
  }

  private func begin(_ service: String) throws {
    try phase.withLock { state in
      if let error = state.failure { throw error }
      state.pending[service] = nil
    }
  }

  private func resolve(_ key: Key) throws {
    guard !engine.cli.dryRun, let required = required[key] else { return }
    let result = Result { try evaluate(key) }
    try check()
    guard case .failure(let error) = result else { return }
    if error is CancellationError { throw error }
    if required {
      abort(key, error: error)
      throw error
    }
    let message: String
    if error is DependencyTimeout {
      message =
        "optional dependency \"\(key.service)\" did not satisfy \"\(key.condition)\" before the timeout"
    } else {
      message = "Optional dependency \(key.service) failed: \(error.localizedDescription)"
    }
    engine.cli.progressWarning(message, resource: .service(key.service), text: message)
  }

  private func evaluate(_ key: Key) throws {
    let condition: ReadinessCondition
    switch key.condition {
    case "running_or_healthy": condition = .running
    case "service_healthy": condition = .healthy
    case "service_completed_successfully": condition = .completed
    default: return
    }
    try engine.waitUntilReady(
      [key.service], timeout: engine.options.seconds("wait-timeout") ?? 0, condition: condition,
      check: check)
  }

  private func abort(_ key: Key, error: any Error) {
    let pending = phase.withLock { state -> [String: [String]] in
      guard state.failure == nil else { return [:] }
      state.failure = error
      return state.pending
    }
    guard !pending.isEmpty else { return }
    var held = Set<String>()
    var optional = Set<String>()
    for service in pending.keys {
      guard let rule = edges[service]?[key.service], rule["condition"].string == key.condition
      else { continue }
      if rule["required"].bool == false {
        optional.insert(service)
      } else {
        held.insert(service)
      }
    }
    var queue = Array(held)
    while let parent = queue.popLast() {
      for service in pending.keys where !held.contains(service) {
        guard let rule = edges[service]?[parent],
          rule["condition"] == "service_started" || rule["required"].bool != false
        else { continue }
        held.insert(service)
        queue.append(service)
      }
    }
    for service in pending.keys.sorted() {
      guard let ids = pending[service], !ids.isEmpty else { continue }
      if optional.contains(service) {
        let message =
          "optional dependency \"\(key.service)\" did not meet condition \"\(key.condition)\": "
          + "service \"\(service)\" is not started, the run was interrupted"
        engine.cli.progressWarning(message, resource: .service(service), text: message)
      }
      let reason =
        held.contains(service)
        ? "\(key.description) not met" : "interrupted by the unmet \(key.description)"
      for id in ids { engine.cli.interruptedStart(id, reason: reason) }
    }
  }
}

struct DependencyTimeout: LocalizedError {
  var errorDescription: String? { "timeout waiting for dependencies" }
}
