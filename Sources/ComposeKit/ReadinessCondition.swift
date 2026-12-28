import Foundation

enum ReadinessCondition {
  case running
  case healthy
  case completed

  var progress: ProgressOperation {
    switch self {
    case .running: .wait(healthy: false)
    case .healthy: .wait(healthy: true)
    case .completed: .waitForExit
    }
  }
}

extension Engine {
  func isReady(_ item: ContainerRecord, healthy: Bool) throws -> Bool {
    if !item.running {
      guard project.isSupervisedOrRestarting(item.id) else {
        throw ComposeError("container \(item.id) is \(item.state)")
      }
      return false
    }
    if item.paused { throw ComposeError("container \(item.id) is paused") }
    if !healthy { return true }
    let observation = project.health(for: item)
    switch observation?.state {
    case .healthy: return true
    case .unhealthy:
      let detail = observation?.failure.map { ": \($0)" } ?? ""
      throw ComposeError("container \(item.id) is unhealthy\(detail)")
    case .starting: return false
    case .unavailable, nil:
      if project.isSupervisedOrRestarting(item.id) { return false }
      throw ComposeError(
        "no health monitor for \(item.id). Run up --force-recreate to start it")
    }
  }

  func completion(
    of instance: ContainerRecord, initial: ContainerRecord, independent: NativeExit?,
    check: () throws -> Void
  ) throws -> Int32? {
    let id = instance.id
    let code: Int32
    if let child = session.attached.withLock({ $0[id] }) {
      if let started = child.instance {
        guard instance.isSameContainer(as: started),
          child.supervised || instance.startIdentity == started.startIdentity
        else { throw ComposeError("container \(id) changed while waiting for completion") }
      }
      guard !child.process.isRunning, instance.operationFinished else { return nil }
      if child.supervised {
        code =
          project.exitCode(for: instance).flatMap(Int32.init(exactly:))
          ?? cli.terminationCode(child.process)
      } else {
        code = attachedExit(child, observed: instance)
      }
    } else {
      guard instance.startIdentity == initial.startIdentity else {
        throw ComposeError("container \(id) changed while waiting for completion")
      }
      guard !instance.running && !project.isSupervised(id) else { return nil }
      guard let result = project.exitCode(for: instance).flatMap(Int32.init(exactly:)) else {
        if instance.operationFinished, !project.isRestarting(id),
          let observer = independent ?? session.nativeExits.withLock({ $0[id] }),
          let observed = try observer.verifiedExitCode(for: instance, check: check)
        {
          return observed
        }
        throw ComposeError(
          "no successful completion observed for dependency \(instance.service ?? id)")
      }
      code = result
    }
    session.jobs.withLock { $0[id] = code }
    return code
  }
}
