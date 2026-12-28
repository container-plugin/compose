import Darwin
import Foundation

extension Engine {
  func events() throws {
    let selected = options.arguments
    let now = Date()
    let bounds = try OperationTimeRange(options: options, now: now)
    guard !bounds.isEmpty else { return }
    if cli.dryRun {
      cli.progressNote("[dry-run] watch project events for \(project.name)", .watch, .compose)
      return
    }

    func snapshot(_ services: [String]) throws -> [String: EventState] {
      var result: [String: EventState] = [:]
      for record in try inventoryRecords(services) where record.emitsComposeEvents {
        result[record.id] = EventState(record: record, health: project.health(for: record)?.state)
      }
      return result
    }

    @discardableResult
    func emit(_ event: ProjectEvent, at time: OperationTimestamp? = nil) throws -> Bool {
      let timestamp = time ?? OperationTimestamp(event.time)
      guard bounds.includes(timestamp) else { return false }
      let line = try event.render(json: options.has("json"), timestamp: timestamp)
      try FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
      return true
    }

    let selectedServices = Set(selected)
    func relevant(_ event: ProjectEvent) -> Bool {
      selectedServices.isEmpty || selectedServices.contains(event.service)
    }
    let replay = bounds.since.map { $0 <= OperationTimestamp(now) } ?? false
    var previous = try snapshot(replay ? [] : selected)
    var recorded = try project.eventHistory()
    var inferred: [ProjectEvent] = []
    if replay {
      let inventory = previous.keys.sorted().flatMap { previous[$0]?.history ?? [] }
        .filter { entry in !recorded.contains { $0.matches(entry.event) } }
      let journal = recorded.map { (event: $0, timestamp: OperationTimestamp($0.time)) }
      let journalKeys = Set(recorded.map(\.key))
      for entry in (journal + inventory).sorted(by: { $0.timestamp < $1.timestamp })
        .suffix(eventHistoryLimit)
      where relevant(entry.event) {
        if try emit(entry.event, at: entry.timestamp), !journalKeys.contains(entry.event.key) {
          inferred.append(entry.event)
        }
      }
      if !selectedServices.isEmpty {
        previous = previous.filter {
          $0.value.record.service.map(selectedServices.contains) ?? false
        }
      }
    } else {
      for event in recorded where relevant(event) && event.time >= now { try emit(event) }
    }

    let until = bounds.until?.date
    let poll = DispatchSemaphore(value: 0)
    while true {
      let remaining = until?.timeIntervalSinceNow ?? .infinity
      if remaining <= 0 { return }
      _ = poll.wait(timeout: .now() + min(0.5, remaining))
      let current = try snapshot(selected)
      let time = Date()
      let history = try project.eventHistory().filter(relevant)
      let known = Set(recorded.map(\.key))
      let additions = history.filter { !known.contains($0.key) }
      for event in additions where !inferred.contains(where: { $0.matches(event) }) {
        try emit(event)
      }
      if let upperBound = bounds.until, OperationTimestamp(time) >= upperBound { return }
      func observed(_ action: String, _ record: ContainerRecord) throws {
        let event = ProjectEvent(time: time, action: action, record: record)
        let lifecycle = ["create", "start", "stop", "destroy"].contains(action)
        let journal = lifecycle ? history : additions
        guard !journal.contains(where: { $0.matches(event) }) else { return }
        if action == "stop" || action == "start" || action.hasPrefix("health_status:") {
          if project.isSupervised(record.id) { return }
        }
        if action == "stop",
          history.contains(where: { $0.action == "die" && $0.sameStart(as: event) })
        {
          return
        }
        if try emit(event), lifecycle {
          inferred.append(event)
          inferred = Array(inferred.suffix(eventHistoryLimit))
        }
      }
      for id in Set(previous.keys).union(current.keys).sorted() {
        let before = previous[id]
        let after = current[id]
        let replaced = before?.created != after?.created
        if let before, after == nil || replaced {
          try observed("destroy", before.record)
        }
        guard let after else { continue }
        if before == nil || replaced {
          try observed("create", after.record)
        }
        let prior = replaced ? nil : before
        if let started = after.started, prior?.started != started {
          try observed("start", after.record)
        }
        if let prior, after.record.operationFinished && !prior.record.operationFinished,
          after.started == nil || prior.started == after.started
        {
          try observed("stop", prior.record)
        }
        if let prior, prior.started == after.started, prior.paused != after.paused,
          after.record.running
        {
          try observed(after.paused ? "pause" : "unpause", after.record)
        }
        if let health = after.health, prior?.health != health {
          try observed("health_status: \(health.rawValue)", after.record)
        }
      }
      previous = current
      recorded = history
    }
  }
}

private let eventHistoryLimit = 256

extension ContainerRecord {
  fileprivate var emitsComposeEvents: Bool {
    isPreStartHook || labels[Label.oneOff] != "True"
  }
}

private struct EventState {
  let record: ContainerRecord
  let health: Health?
  let paused: Bool
  init(record: ContainerRecord, health: Health?) {
    self.record = record
    self.health = health
    paused = record.paused
  }
  var created: String? { record.raw["configuration"]["creationDate"].string }
  var started: String? { record.raw["status"]["startedDate"].string }

  var history: [(event: ProjectEvent, timestamp: OperationTimestamp)] {
    [("create", created), ("start", started)].compactMap { action, stamp in
      guard let stamp, let time = OperationTimestamp.calendarTimestamp(stamp) else { return nil }
      return (ProjectEvent(time: time.date, action: action, record: record), time)
    }
  }
}

private struct ProjectEvent: Codable {
  let key: UUID
  let time: Date
  let action: String
  let id: String
  let service: String
  let created: String?
  let started: String?
  let attributes: [String: String]
  let supervisor: UUID?

  init(
    time: Date, action: String, record: ContainerRecord, extra: [String: String] = [:],
    supervisor: UUID? = nil
  ) {
    key = UUID()
    self.time = time
    self.action = action
    id = record.id
    service = record.service ?? ""
    created = record.raw["configuration"]["creationDate"].string
    started = record.raw["status"]["startedDate"].string
    self.supervisor = supervisor
    var attributes = record.labels.filter { !$0.key.hasPrefix("com.docker.compose.") }
    attributes["name"] = record.id
    attributes["image"] = record.image
    self.attributes = attributes.merging(extra) { _, new in new }
  }

  func matches(_ other: ProjectEvent) -> Bool {
    guard action == other.action else { return false }
    if action == "create" || action == "destroy" {
      return id == other.id && service == other.service && created == other.created
    }
    return sameStart(as: other)
  }

  func sameStart(as other: ProjectEvent) -> Bool {
    id == other.id && service == other.service && created == other.created
      && started == other.started
  }

  func render(json: Bool, timestamp: OperationTimestamp) throws -> String {
    if json {
      let event: Value = [
        "time": .string(timestamp.rfc3339(in: .current)),
        "type": "container", "action": .string(action),
        "id": .string(id), "service": .string(service),
        "attributes": .object(attributes.mapValues(Value.string)),
      ]
      return try event.json()
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
    let details = attributes.keys.sorted().map { "\($0)=\(attributes[$0, default: ""])" }
    return
      "\(formatter.string(from: time)) container \(action) \(id) (\(details.joined(separator: ", ")))"
  }
}

extension Project {
  private var eventFile: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/Application Support/container-compose/events", isDirectory: true
      )
      .appendingPathComponent(digest(name) + ".json")
  }

  var eventRevision: ino_t? {
    var info = stat()
    return lstat(eventFile.path, &info) == 0 ? info.st_ino : nil
  }

  fileprivate func eventHistory() throws -> [ProjectEvent] {
    do {
      return try JSONDecoder().decode([ProjectEvent].self, from: Data(contentsOf: eventFile))
    } catch CocoaError.fileReadNoSuchFile {
      return []
    }
  }

  func supervisedExits(
    since: Date, matching supervisors: [String: UUID]
  ) throws -> [(key: UUID, id: String, service: String, code: Int32, time: Date)] {
    guard !supervisors.isEmpty else { return [] }
    return try eventHistory().compactMap { event in
      guard event.action == "die", event.time >= since, let supervisor = event.supervisor,
        supervisor == supervisors[event.id],
        let code = event.attributes["exitCode"].flatMap(Int32.init)
      else { return nil }
      return (event.key, event.id, event.service, code, event.time)
    }
  }

  func recordEvent(
    _ action: String, for record: ContainerRecord, attributes: [String: String] = [:],
    supervisor: UUID? = nil
  ) {
    guard record.emitsComposeEvents, record.project == name else { return }
    do {
      let directory = eventFile.deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let fd = open(eventFile.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw ComposeError("cannot open event lock") }
      defer { close(fd) }
      guard flock(fd, LOCK_EX) == 0 else { throw ComposeError("cannot lock event history") }
      var history = try eventHistory()
      history.append(
        ProjectEvent(
          time: Date(), action: action, record: record, extra: attributes, supervisor: supervisor))
      try RuntimeFile(
        location: eventFile, contents: JSONEncoder().encode(history.suffix(eventHistoryLimit)),
        mode: 0o600
      ).install()
    } catch {
      warn("cannot save \(action) event for \(record.id): \(error.localizedDescription)")
    }
  }
}
