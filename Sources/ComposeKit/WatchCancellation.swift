import Foundation
import Synchronization

final class WatchCancellation: Sendable {
  private let cancelled = Mutex(false)
  private let wake = DispatchSemaphore(value: 0)

  func cancel() {
    cancelled.withLock {
      guard !$0 else { return }
      $0 = true
      wake.signal()
    }
  }

  func check() throws {
    try admit {}
  }

  func admit<T>(_ launch: () throws -> T) throws -> T {
    try cancelled.withLock {
      guard !$0 else { throw CancellationError() }
      return try launch()
    }
  }

  func waitForChanges() -> Bool {
    guard (try? check()) != nil else { return false }
    return wake.wait(timeout: .now() + .milliseconds(300)) == .timedOut
  }
}
