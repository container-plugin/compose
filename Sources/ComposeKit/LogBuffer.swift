import Dispatch
import Foundation
import NIOCore
import Synchronization

struct BufferedLogLines {
  private let limit: Int
  // A nil partial discards the rest of an oversized line through its newline.
  private var partial: Data? = Data()

  init(limit: Int) { self.limit = max(16 * 1024, limit) }

  mutating func append(_ bytes: Data, emit: (Data) -> Void) {
    var start = bytes.startIndex
    while start < bytes.endIndex {
      let newline = bytes[start...].firstIndex(of: 10)
      let end = newline.map { $0 + 1 } ?? bytes.endIndex
      if let length = partial?.count, end - start <= limit - length {
        if length == 0, newline != nil {
          emit(bytes.subdata(in: start..<end))
        } else {
          partial?.append(bytes[start..<end])
          if newline != nil, let partial { emit(partial) }
        }
      } else {
        partial = nil
      }
      if newline != nil { partial = Data() }
      start = end
    }
  }

  func finish(emit: (Data) -> Void) {
    if let partial, !partial.isEmpty { emit(partial) }
  }
}

final class LogBuffer: Sendable {
  private struct Pending {
    var chunks = CircularBuffer<LogChunk>(initialCapacity: 16)
    var bytes = 0
    var draining = false
  }

  let limit: Int
  private let pending = Mutex(Pending())
  private let worker = DispatchQueue(label: "compose.log-buffer")

  init(limit: Int) { self.limit = limit }

  func append(_ chunk: LogChunk, consume: @escaping @Sendable (LogChunk) -> Void) {
    let startDrain = pending.withLock { pending in
      let length = chunk.bytes.count
      // A single oversized chunk can pass through when the queue is empty.
      guard pending.chunks.isEmpty || length <= limit - pending.bytes else { return false }
      pending.chunks.append(chunk)
      pending.bytes += length
      guard !pending.draining else { return false }
      pending.draining = true
      return true
    }
    if startDrain {
      worker.async { [self] in
        while let chunk = pop() { consume(chunk) }
      }
    }
  }

  private func pop() -> LogChunk? {
    pending.withLock { pending in
      guard let chunk = pending.chunks.popFirst() else {
        pending.draining = false
        return nil
      }
      pending.bytes -= chunk.bytes.count
      return chunk
    }
  }

  func waitUntilDrained() { worker.sync {} }
}
