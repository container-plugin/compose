import Darwin
import Foundation

struct WatchPlan: Sendable {
  let selected: [String]
  let rules: [WatchRule]
  let rebuilds: Set<String>
  let snapshots: [[String: WatchFile]]
}

extension Engine {
  private var prunesWatchImages: Bool {
    options.command == "watch" && !options.has("prune=false")
  }

  func watch() throws {
    let selected = try project.order(options.arguments, dependencies: .none)
    guard !selected.isEmpty else { throw ComposeError("no service selected for watch") }
    let plan = try watchPlan(selected)
    let cancellation = cli.dryRun ? nil : WatchCancellation()
    let startup = try options.has("no-up") ? nil : watchStartup(cancellation: cancellation)
    try startup?.validateLifecycle()
    guard let cancellation else {
      try startup?.lifecycle()
      previewWatch(plan)
      return
    }
    let signalQueue = DispatchQueue(label: "compose.watch-signals")
    let signals = [SIGINT, SIGTERM].map { number in
      let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
      let registered = DispatchSemaphore(value: 0)
      source.setRegistrationHandler { registered.signal() }
      source.setEventHandler { cancellation.cancel() }
      source.activate()
      registered.wait()
      return (source, signal(number, { _ in }))
    }
    defer {
      for (source, _) in signals { source.cancel() }
      signalQueue.sync {}
      for (source, previous) in signals { signal(Int32(source.handle), previous) }
    }
    do {
      if let startup {
        try startup.withWatchLock {
          try startup.lifecycle()
          try cancellation.check()
          try startup.refreshHosts()
        }
      }
      try watchChanges(plan, cancellation: cancellation)
    } catch is CancellationError {}
  }

  func previewWatch(_ plan: WatchPlan) {
    for rule in plan.rules {
      cli.progressNote(
        "[dry-run] watch \(rule.service): \(rule.path)", .watch, .service(rule.service))
    }
    if prunesWatchImages {
      for service in plan.rebuilds.sorted() {
        cli.progressNote(
          "[dry-run] prune former image after rebuilding \(service) if safe", .remove,
          .service(service))
      }
    }
  }

  func watchPlan(_ requested: [String]) throws -> WatchPlan {
    let selected = try project.order(requested, dependencies: options.has("no-deps") ? .none : .all)
    let rules = try selected.flatMap { service -> [WatchRule] in
      let config = project.model["services"][service]
      let triggers = config["develop"]["watch"].array
      guard !triggers.isEmpty else { return [] }
      let dockerIgnore = try WatchDockerIgnore(build: config["build"], directory: project.directory)
      return try triggers.compactMap {
        try WatchRule(
          service: service, rule: $0, config: config, project: project, dockerIgnore: dockerIgnore)
      }
    }
    guard !rules.isEmpty else {
      throw ComposeError("none of the selected services has an enabled develop.watch rule")
    }

    let rebuilds = Set(
      rules.compactMap { rule in
        if case .rebuild = rule.action { return rule.service }
        return nil
      })
    for service in rebuilds.sorted() {
      let engine = watchRebuild(service)
      try engine.validateLifecycle()
      switch try BuildBackend(options: engine.options) {
      case .apple:
        _ = try ImageBuild(
          ImageService(service, project: project), project: project, options: engine.options)
      case .buildx(let builder):
        _ = try BuildxBuild(builder, services: [service], engine: engine)
      }
    }
    let restarts = Set(
      rules.compactMap { rule in
        switch rule.action {
        case .restart, .sync(_, .restart?, _): return rule.service
        default: return nil
        }
      })
    let selectedServices = Set(selected)
    if !restarts.isEmpty {
      try watchRestart(restarts, within: selectedServices).validateLifecycle()
    }
    let snapshots = try rules.map { try $0.snapshot() }
    return WatchPlan(selected: selected, rules: rules, rebuilds: rebuilds, snapshots: snapshots)
  }

  func watchChanges(
    _ plan: WatchPlan, cancellation: WatchCancellation, applyingChanges: (Bool) -> Void = { _ in }
  ) throws {
    let engine = Engine(
      project: project, options: options, cli: cli.watching(cancellation), session: session)
    try engine.watchChanges(plan, applyingChanges: applyingChanges)
  }

  private func watchChanges(_ plan: WatchPlan, applyingChanges: (Bool) -> Void) throws {
    guard let cancellation = cli.watchCancellation else { return }
    try cancellation.check()
    let rules = plan.rules
    let indexesByService = Dictionary(grouping: rules.indices) { rules[$0].service }
    let selected = plan.selected
    let selectedServices = Set(selected)
    var previous = plan.snapshots
    for index in rules.indices {
      try cancellation.check()
      let rule = rules[index]
      guard case .sync(let target, _, true) = rule.action else { continue }
      try withWatchLock {
        let snapshot = try rule.snapshot()
        let changed = snapshot.keys.filter {
          snapshot[$0]?.isRegular == true && rule.shouldInitiallySync($0)
        }.sorted().map { source in
          WatchCopy(
            source: source, target: rule.destination(source, target: target), kind: .regular)
        }
        _ = try syncWatchPaths(changed, removed: [:], service: rule.service, targets: [target])
        previous[index] = snapshot
      }
    }

    try cancellation.check()
    cli.progressNote("Watch enabled", .watch, .compose)
    var observed = previous
    var pending = Set<String>()
    let clock = ContinuousClock()
    var lastChange: ContinuousClock.Instant?
    while cancellation.waitForChanges() {
      try cancellation.check()
      var current = try rules.map { try $0.snapshot() }
      for index in rules.indices where current[index] != observed[index] {
        pending.insert(rules[index].service)
        lastChange = clock.now
      }
      observed = current
      guard let changedAt = lastChange, clock.now - changedAt >= .milliseconds(500) else {
        continue
      }
      let changed = selected.filter(pending.contains)
      pending.removeAll()
      lastChange = nil
      var failed = Set<String>()
      func reportFailure(_ error: Error, for service: String) {
        failed.insert(service)
        let detail = error.localizedDescription
        cli.progressWarning(
          "watch update for \(service) failed\(detail.isEmpty ? "" : ": " + detail)",
          resource: .service(service), text: "Watch update failed")
      }
      applyingChanges(true)
      defer { applyingChanges(false) }
      do {
        try withWatchLock {
          var restarts = Set<String>()
          var restartReplicas: [String: [String: ContainerRecord]] = [:]
          var rebuilt = Set<String>()
          var blocked = Set<String>()
          var hooks: [(String, [WatchExec], [String: ContainerRecord])] = []
          for service in changed {
            try cancellation.check()
            do {
              let indexes = indexesByService[service] ?? []
              let rebuild = indexes.contains { index in
                if case .rebuild = rules[index].action { return previous[index] != current[index] }
                return false
              }
              if rebuild {
                try cli.report(.rebuild, .service(service)) {
                  if !cli.progressMode.replacesNativeOutput { warn("Rebuilding \(service)") }
                  try watchRebuild(service).lifecycle()
                }
                rebuilt.insert(service)
                for index in indexes {
                  if case .sync = rules[index].action {
                    current[index] = try rules[index].snapshot()
                    observed[index] = current[index]
                  }
                }
              }
              var batch = WatchBatch()
              for index in indexes where previous[index] != current[index] {
                try batch.add(rule: rules[index], before: previous[index], after: current[index])
              }
              for index in indexes where !batch.removed.isEmpty {
                batch.preserveTargets(of: rules[index], in: current[index])
              }
              guard batch.hasChanges else { continue }
              let synced = try syncWatchPaths(
                batch.copies.values.sorted { $0.target < $1.target },
                removed: batch.removed,
                service: service, targets: batch.targets)
              if (batch.restartAfterSync || !batch.hooks.isEmpty) && !synced.stopped.isEmpty {
                blocked.insert(service)
                let names = synced.stopped.joined(separator: ", ")
                cli.progressWarning(
                  "watch update for \(service) cannot sync stopped replicas: \(names)",
                  resource: .service(service), text: "Watch sync follow-up skipped")
                continue
              }
              if !rebuild
                && (batch.restart || (!synced.replicas.isEmpty && batch.restartAfterSync))
              {
                restarts.insert(service)
                if batch.restartAfterSync && !synced.replicas.isEmpty {
                  restartReplicas[service] = synced.replicas
                }
              }
              if !synced.replicas.isEmpty && !batch.hooks.isEmpty {
                hooks.append((service, batch.hooks, synced.replicas))
              }
            } catch {
              try cancellation.check()
              reportFailure(error, for: service)
            }
          }
          try cancellation.check()
          if !restarts.isEmpty {
            let names = restarts.sorted().joined(separator: ", ")
            let eligible = selectedServices.subtracting(rebuilt).subtracting(failed).subtracting(
              blocked)
            let restart = try watchRestart(restarts, within: eligible)
            do {
              try cli.report(.restart, .service(names)) {
                if !cli.progressMode.replacesNativeOutput { warn("Restarting \(names)") }
                try restart.restartExisting(syncedReplicas: restartReplicas)
              }
            } catch {
              try cancellation.check()
              for service in restart.options.arguments { reportFailure(error, for: service) }
            }
          }
          for (service, actions, synced) in hooks where !failed.contains(service) {
            do {
              let replicas = try records([service]).filter {
                $0.running && synced[$0.id]?.isSameContainer(as: $0) == true
              }
              for hook in actions {
                for replica in replicas { try hook.apply(to: replica, cli: cli) }
              }
            } catch {
              try cancellation.check()
              reportFailure(error, for: service)
            }
          }
        }
      } catch {
        try cancellation.check()
        for service in changed where !failed.contains(service) {
          reportFailure(error, for: service)
        }
      }
      for service in changed where !failed.contains(service) {
        for index in indexesByService[service] ?? [] { previous[index] = current[index] }
      }
    }
  }

  private func watchStartup(cancellation: WatchCancellation?) throws -> Engine {
    var definition = project
    var startup = options
    startup.command = "up"
    startup.flags["detach"] = []
    startup.flags["remove-orphans=false"] = []
    if options.has("quiet") {
      startup.flags["quiet-build"] = []
      startup.flags["quiet-pull"] = []
    }
    for service in try project.order(options.arguments) {
      let config = project.model["services"][service]
      if !config["build"].isNull && !config["develop"].isNull {
        definition.model["services"][service]["pull_policy"] = "build"
      }
    }
    return Engine(project: definition, options: startup, cli: cli.watching(cancellation))
  }

  private var watchLifecycleSession: Session {
    session.watchExitUpdate.withLock { $0 == nil } ? Session() : session
  }

  private func watchRebuild(_ service: String) -> Engine {
    var flags: [String: [String]] = [
      "detach": [], "no-deps": [], "build": [], "force-recreate": [], "remove-orphans=false": [],
    ]
    if options.has("quiet") || options.has("quiet-build") { flags["quiet-build"] = [] }
    flags["timeout"] = options.flags["timeout"]
    flags["scale"] = options.values("scale").filter { $0.hasPrefix(service + "=") }
    var rebuild = options.nested("up", arguments: [service], flags: flags)
    if prunesWatchImages { rebuild.watchPruneService = service }
    return Engine(project: project, options: rebuild, cli: cli, session: watchLifecycleSession)
  }

  private func watchRestart(_ services: Set<String>, within selected: Set<String>) throws -> Engine
  {
    let ordered = try project.order(selected.sorted())
    let configs = project.services
    var restarting = services
    for candidate in ordered where selected.contains(candidate) {
      if configs[candidate]?["depends_on"].object.contains(where: {
        restarting.contains($0.key) && $0.value["restart"].bool == true
      }) == true {
        restarting.insert(candidate)
      }
    }
    var flags: [String: [String]] = ["no-deps": []]
    flags["timeout"] = options.flags["timeout"]
    var definition = project
    let relevant = Set(ordered)
    definition.model["services"] = .object(configs.filter { relevant.contains($0.key) })
    return Engine(
      project: definition,
      options: options.nested(
        "restart", arguments: ordered.filter(restarting.contains), flags: flags),
      cli: cli, session: watchLifecycleSession)
  }

  private func withWatchLock(_ action: () throws -> Void) throws {
    try session.acquire(project.name, dryRun: cli.dryRun, cancellation: cli.watchCancellation)
    defer { session.release() }
    try action()
  }

  private func syncWatchPaths(
    _ copies: [WatchCopy], removed: [String: WatchFile.Kind], service: String, targets: Set<String>
  ) throws -> WatchSyncResult {
    guard !copies.isEmpty || !removed.isEmpty else { return WatchSyncResult() }
    let allReplicas = try records([service])
    let replicas = allReplicas.filter(\.running)
    let stopped = allReplicas.filter { !$0.running }.map(\.id)
    guard !replicas.isEmpty else { return WatchSyncResult(stopped: stopped) }
    let config = project.model["services"][service]
    let configured = try WatchMount.configured(for: config, in: project)
    let targetMounts = try targets.sorted().map { target in
      (
        target,
        try WatchRule.writableMount(
          target, mounts: configured, readOnly: config["read_only"].bool == true, service: service)
      )
    }
    let mountsByReplica = try replicas.map { replica in
      let config = replica.raw["configuration"]
      let mounts = WatchMount.observed(in: config, matching: configured)
      return try targetMounts.compactMap { target, expected in
        let observed = try WatchRule.writableMount(
          target, mounts: mounts, readOnly: config["readOnly"].bool == true, service: service)
        guard observed == expected else {
          throw ComposeError("watch sync target \(target) has an unexpected mount in \(replica.id)")
        }
        return observed
      }
    }
    for copy in copies {
      let resolved = URL(fileURLWithPath: copy.source).resolvingSymlinksInPath().path
      guard resolved == copy.source, try WatchFile.read(copy.source)?.kind == copy.kind else {
        throw ComposeError("watch source changed during synchronization: \(copy.source)")
      }
    }

    let mountRoots = Set(targetMounts.compactMap { $0.1 })
    let directories = copies.filter { $0.kind == .directory }.map(\.target)
    let files = copies.filter { $0.kind == .regular }
    let removedFiles = removed.keys.filter { removed[$0] == .regular }.sorted()
    let removedDirectories = removed.keys.filter {
      removed[$0] == .directory && !mountRoots.contains($0)
    }
    .sorted(by: >)
    let directoryReplacements = Set(removedDirectories).intersection(files.map(\.target))
    let replacementTargets = directoryReplacements.sorted()
    let otherFileTargets = files.map(\.target).filter { !directoryReplacements.contains($0) }

    for replica in replicas {
      try checkWatchPaths(
        removedFiles + removedDirectories + directories, replica: replica,
        script: Self.watchPathGuard)
      try checkWatchPaths(
        otherFileTargets, replica: replica, script: Self.watchFileDestinationGuard())
      try checkWatchPaths(
        replacementTargets, replica: replica,
        script: Self.watchFileDestinationGuard(allowDirectory: true))
    }
    cli.progressNote("Syncing files to \(service)", .sync, .service(service))
    for (replica, mounts) in zip(replicas, mountsByReplica) {
      try checkWatchPaths(
        removedFiles, replica: replica,
        script: Self.watchPathGuard + "\n" + Self.watchRemoveFiles)
      try checkWatchPaths(
        removedDirectories, replica: replica,
        script: Self.watchPathGuard + "\n" + Self.watchRemoveEmptyDirectories)
      try checkWatchPaths(
        replacementTargets, replica: replica, script: Self.watchFileDestinationGuard())
      try checkWatchPaths(
        directories, replica: replica,
        script: Self.watchPathGuard + "\n" + Self.watchCreateDirectories)
      for file in files {
        do {
          if file.source.contains(":") || file.target.contains(":")
            || mounts.contains(where: {
              file.target == $0 || file.target.hasPrefix($0 + "/")
            })
          {
            try file.stream(to: replica, cli: cli)
          } else {
            _ = try cli.capture(["cp", file.source, "\(replica.id):\(file.target)"])
          }
        } catch {
          try cli.watchCancellation?.check()
          throw ComposeError(
            "could not sync \(file.source) to \(replica.id):\(file.target): \(error.localizedDescription)"
          )
        }
      }
    }
    return WatchSyncResult(
      replicas: Dictionary(uniqueKeysWithValues: replicas.map { ($0.id, $0) }), stopped: stopped)
  }

  private func checkWatchPaths(_ paths: [String], replica: ContainerRecord, script: String) throws {
    for offset in stride(from: 0, to: paths.count, by: 32) {
      let chunk = paths.dropFirst(offset).prefix(32)
      _ = try cli.capture(["exec", replica.id, "sh", "-c", script, "watch"] + chunk)
    }
  }

  private static let watchPathGuard = #"""
    set -eu
    for path do
      parent="$path"
      while [ -n "$parent" ]; do
        if [ -L "$parent" ]; then
          printf '%s\n' "watch refuses symbolic link $parent" >&2
          exit 1
        fi
        parent="${parent%/*}"
      done
    done
    """#

  private static func watchFileDestinationGuard(allowDirectory: Bool = false) -> String {
    watchPathGuard + "\nallow_directory=\(allowDirectory ? 1 : 0)\n" + #"""
      for path do
        if [ "$allow_directory" = 1 ] && [ -d "$path" ]; then
          continue
        fi
        if [ -e "$path" ] && [ ! -f "$path" ]; then
          printf '%s\n' "watch destination is not a regular file: $path" >&2
          exit 1
        fi
      done
      """#
  }

  private static let watchRemoveFiles = #"""
    for path do
      if [ -f "$path" ]; then
        rm -f -- "$path"
      fi
    done
    """#

  private static let watchRemoveEmptyDirectories = #"""
    for path do
      [ -d "$path" ] || continue
      for entry in "$path"/* "$path"/.[!.]* "$path"/..?*; do
        if [ -e "$entry" ] || [ -L "$entry" ]; then
          continue 2
        fi
      done
      rmdir -- "$path"
    done
    """#

  private static let watchCreateDirectories = #"""
    for path do
      mkdir -p -- "$path"
    done
    """#
}

private struct WatchSyncResult {
  var replicas: [String: ContainerRecord] = [:]
  var stopped: [String] = []
}

private struct WatchBatch {
  var restart = false
  var restartAfterSync = false
  var copies: [String: WatchCopy] = [:]
  var removed: [String: WatchFile.Kind] = [:]
  var targets: Set<String> = []
  var hooks: [WatchExec] = []

  var hasChanges: Bool { restart || !copies.isEmpty || !removed.isEmpty }

  mutating func add(rule: WatchRule, before: [String: WatchFile], after: [String: WatchFile]) throws
  {
    switch rule.action {
    case .rebuild: break
    case .restart: restart = true
    case .sync(let target, let followUp, _):
      targets.insert(target)
      for (source, entry) in before {
        if let replacement = after[source] {
          guard replacement.kind != entry.kind else { continue }
        } else if try !rule.sourceWasRemoved(source) {
          continue
        }
        removed[rule.destination(source, target: target)] = entry.kind
      }
      for (source, entry) in after where before[source] != entry {
        let destination = rule.destination(source, target: target)
        copies[destination] = WatchCopy(source: source, target: destination, kind: entry.kind)
      }
      switch followUp {
      case .restart: restartAfterSync = true
      case .execute(let hook): hooks.append(hook)
      case nil: break
      }
    }
  }

  mutating func preserveTargets(of rule: WatchRule, in snapshot: [String: WatchFile]) {
    guard case .sync(let target, _, _) = rule.action else { return }
    for (source, entry) in snapshot {
      let destination = rule.destination(source, target: target)
      if removed[destination] == entry.kind { removed[destination] = nil }
      if removed.isEmpty { break }
    }
  }
}
