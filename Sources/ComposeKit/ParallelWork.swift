import Foundation
import Synchronization

struct ParallelOrder {
  fileprivate var prerequisites: [Set<Int>]
  var observations = Set<Int>()

  init(_ count: Int) {
    prerequisites = Array(repeating: [], count: count)
  }

  mutating func require(_ predecessor: Int, before index: Int) {
    precondition(predecessor < index)
    prerequisites[index].insert(predecessor)
  }

  mutating func serialize<Key: Hashable>(_ keys: [[Key]]) {
    var previous: [Key: Int] = [:]
    for (index, itemKeys) in keys.enumerated() {
      for key in Set(itemKeys) {
        if let predecessor = previous.updateValue(index, forKey: key) {
          require(predecessor, before: index)
        }
      }
    }
  }
}

extension Engine {
  var runsSerially: Bool { cli.dryRun || options.parallelLimit == 1 }

  func parallelMap<Item: Sendable, Output: Sendable>(
    _ items: [Item], after order: ParallelOrder, serial: Bool = false,
    perform: @escaping @Sendable (Item) throws -> Output
  ) throws -> [Output] {
    guard items.count > 1, !cli.dryRun,
      !order.observations.isEmpty || (!runsSerially && !serial)
    else { return try items.map(perform) }
    let limit = serial ? 1 : options.parallelLimit
    let width = limit > 0 ? min(items.count, limit) : items.count
    let queue = DispatchQueue(label: "compose.parallel-work", attributes: .concurrent)
    let available = DispatchSemaphore(value: 0)
    let completed = Mutex<[(Int, Result<Output, any Error>)]>([])
    var pending = Array(items.indices)
    var finished = Set<Int>()
    var values = [Output?](repeating: nil, count: items.count)
    var failure: (index: Int, error: any Error)?
    var running = 0
    var slots = 0
    while !pending.isEmpty || running > 0 {
      while let next = pending.firstIndex(where: {
        (slots < width || order.observations.contains($0))
          && $0 < (failure?.index ?? items.count) && order.prerequisites[$0].isSubset(of: finished)
      }) {
        let index = pending.remove(at: next)
        let item = items[index]
        running += 1
        if !order.observations.contains(index) { slots += 1 }
        queue.async {
          let result = Result { try perform(item) }
          completed.withLock { $0.append((index, result)) }
          available.signal()
        }
      }
      guard running > 0 else { break }
      available.wait()
      repeat {
        let (index, result) = completed.withLock { $0.removeFirst() }
        running -= 1
        if !order.observations.contains(index) { slots -= 1 }
        switch result {
        case .success(let value):
          values[index] = value
          finished.insert(index)
        case .failure(let error):
          if index < (failure?.index ?? items.count) { failure = (index, error) }
        }
      } while available.wait(timeout: .now()) == .success
    }
    if let failure { throw failure.error }
    return values.map { $0! }
  }
}
