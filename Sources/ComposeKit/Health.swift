import Foundation

enum Health: String, Codable {
  case starting, healthy, unhealthy, unavailable
}

struct HealthObservation: Codable {
  let instance: String
  let state: Health
  let failure: String?
}

struct ScheduledHealthLease: Codable {
  let runID: String
  let observer: UUID
}

extension Project {
  func scheduledHealthLeaseFile(_ id: String) -> URL {
    runtimeFiles(id).appendingPathComponent("health-monitor")
  }

  func claimScheduledHealth(_ id: String, lease: ScheduledHealthLease) throws -> FileHandle {
    try RuntimeFile(
      location: scheduledHealthLeaseFile(id),
      contents: JSONEncoder().encode(lease), mode: 0o600
    ).installLocked()
  }

  func health(
    for record: ContainerRecord, includingUnavailable: Bool = false
  ) -> HealthObservation? {
    guard record.running else { return nil }
    let observing = record.oneOff ? isObservingRun(record) : isSupervised(record.id)
    guard observing else { return nil }
    guard record.scheduled else { return healthObservation(for: record) }
    let file = scheduledHealthLeaseFile(record.id)
    guard let contents = activeLease(file),
      let lease = try? JSONDecoder().decode(ScheduledHealthLease.self, from: contents),
      lease.runID == record.labels[Label.runID]
    else {
      guard includingUnavailable, let instance = record.startIdentity else { return nil }
      return HealthObservation(instance: instance, state: .unavailable, failure: nil)
    }
    let observation = healthObservation(for: record, observer: lease.observer)
    return activeLease(file) == contents ? observation : nil
  }

  func hasHealthcheck(_ record: ContainerRecord) -> Bool {
    if record.scheduled { return health(for: record) != nil }
    if healthObservation(for: record) != nil { return true }
    guard let settings = serviceSettings(for: record) else { return false }
    if let config = settings.healthcheckConfig {
      return (try? Healthcheck(config)) != nil
    }
    return settings.healthcheck != nil
  }

  private func healthFile(_ record: ContainerRecord, observer: UUID?) -> URL {
    let name = observer.map { "health-observation-\($0.uuidString).json" } ?? "health.json"
    return runtimeFiles(record.id).appendingPathComponent(name)
  }

  private func healthObservation(for record: ContainerRecord, observer: UUID? = nil)
    -> HealthObservation?
  {
    guard record.project == name, let instance = record.startIdentity else { return nil }
    let url = healthFile(record, observer: observer)
    guard let data = try? Data(contentsOf: url),
      let observation = try? JSONDecoder().decode(HealthObservation.self, from: data),
      observation.instance == instance
    else { return nil }
    return observation
  }

  func saveHealth(
    _ state: Health, for record: ContainerRecord, observer: UUID? = nil, failure: String? = nil
  ) throws {
    guard record.project == name, let instance = record.startIdentity else {
      throw ComposeError("cannot identify container start for \(record.id)")
    }
    let changed = healthObservation(for: record, observer: observer)?.state != state
    let observation = HealthObservation(instance: instance, state: state, failure: failure)
    let contents = try JSONEncoder().encode(observation)
    try RuntimeFile(
      location: healthFile(record, observer: observer), contents: contents, mode: 0o600
    )
    .install()
    if changed {
      recordEvent("health_status: \(state.rawValue)", for: record)
    }
  }
}

extension Engine {
  func oneOffHealthInventory(
    for instance: ContainerRecord, check: () throws -> Void, onFailure: () throws -> Void = {}
  ) throws -> [ContainerRecord] {
    let deadline = DispatchTime.now() + .seconds(5)
    let timer = DispatchSemaphore(value: 0)
    var retrying = false
    while true {
      try check()
      do {
        return try cli.supervisionInventory(timeout: 5) {
          try check()
          guard DispatchTime.now() < deadline else {
            throw ComposeError("timed out checking health for \(instance.id)")
          }
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        guard instance.scheduled, DispatchTime.now() < deadline else { throw error }
        if !retrying {
          try onFailure()
          retrying = true
        }
        let next = min(deadline, .now() + .milliseconds(250))
        while DispatchTime.now() < next {
          try check()
          _ = timer.wait(timeout: min(next, .now() + .milliseconds(40)))
        }
      }
    }
  }

  func resolveHealthcheck(
    _ config: Value, for record: ContainerRecord, check: @escaping () throws -> Void
  ) throws -> Healthcheck? {
    guard !Healthcheck.disabled(config) else { return nil }
    return try Healthcheck(config, image: imageHealthConfig(for: record, check: check))
  }

  func monitorHealth(
    _ check: Healthcheck, for instance: ContainerRecord, probeImmediately: Bool = false,
    while isActive: () -> Bool, publish: (Health, String?) throws -> Void
  ) throws {
    let poll = DispatchSemaphore(value: 0)
    let started = ProcessInfo.processInfo.systemUptime
    var state = Health.starting
    var lastFailure: String?
    var failures = 0
    var invalidated = false
    let firstInterval = check.startPeriod > 0 ? check.startInterval : check.interval
    func checkAttempt() throws {
      guard isActive() else { throw CancellationError() }
    }
    func wait(_ duration: Double) -> Bool {
      let deadline = DispatchTime.now() + duration
      while isActive() {
        guard DispatchTime.now() < deadline else { return true }
        _ = poll.wait(timeout: min(deadline, .now() + .milliseconds(40)))
      }
      return false
    }
    func inventory(verifying: Bool = false) throws -> [ContainerRecord]? {
      guard instance.scheduled else { return try? cli.supervisionInventory(check: checkAttempt) }
      var interrupted = false
      let records = try oneOffHealthInventory(for: instance, check: checkAttempt) {
        interrupted = true
        if !invalidated, state != .starting { try publish(.starting, nil) }
        invalidated = true
      }
      return verifying && interrupted ? nil : records
    }
    guard probeImmediately || wait(firstInterval) else { return }
    while isActive() {
      guard let records = try inventory() else {
        guard wait(0.25) else { return }
        continue
      }
      guard let current = records.first(where: { $0.id == instance.id }),
        current.isSameContainer(as: instance), current.running,
        current.startIdentity == instance.startIdentity, isActive()
      else { return }
      if current.paused {
        guard wait(0.25) else { return }
        continue
      }
      let elapsed = ProcessInfo.processInfo.systemUptime - started
      var next = state
      var failure: String?
      var nextFailures = failures
      let probe: Healthcheck.ProbeResult
      do {
        probe = try check.probe(current, cli: cli, check: checkAttempt)
      } catch is CancellationError {
        return
      }
      switch probe {
      case .passed:
        nextFailures = 0
        next = .healthy
      case .failed(let detail) where state != .starting || elapsed >= check.startPeriod:
        nextFailures += 1
        if nextFailures >= check.retries {
          next = .unhealthy
          failure = detail
        }
      case .failed: break
      }
      let hasFreshHealth = !invalidated || next != .healthy || nextFailures == 0
      if hasFreshHealth && (invalidated || next != state || failure != lastFailure) {
        if let records = try inventory(verifying: true) {
          guard let observed = records.first(where: { $0.id == instance.id }),
            observed.isSameContainer(as: instance), observed.running,
            observed.startIdentity == instance.startIdentity
          else { return }
          if !observed.paused {
            try publish(next, failure)
            state = next
            lastFailure = failure
            invalidated = false
          }
        } else if instance.scheduled {
          continue
        }
      }
      failures = nextFailures
      let startup =
        state == .starting
        && ProcessInfo.processInfo.systemUptime - started < check.startPeriod
      let interval = startup ? check.startInterval : check.interval
      guard wait(interval) else { return }
    }
  }
}
