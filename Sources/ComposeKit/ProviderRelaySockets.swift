import Darwin
import Foundation
import Network
import Synchronization

struct ProviderLoopbackRoute: Sendable {
  let port: UInt16
  let addresses: [NWEndpoint.Host]
  let upstream: NWEndpoint.Port

  init?(_ endpoint: ProviderEndpoint) {
    guard endpoint.local, let upstream = NWEndpoint.Port(rawValue: endpoint.upstreamPort) else {
      return nil
    }
    self.port = endpoint.port
    self.upstream = upstream
    if endpoint.host == "localhost" || endpoint.host == "localhost." || endpoint.wildcard {
      let v4: NWEndpoint.Host = "127.0.0.1"
      let v6: NWEndpoint.Host = "::1"
      addresses = endpoint.host.contains(":") ? [v6, v4] : [v4, v6]
    } else if let address = IPv4Address(endpoint.host) {
      addresses = [.ipv4(address)]
    } else if let address = IPv6Address(endpoint.host) {
      let bytes = address.rawValue
      if bytes.prefix(12) == Data(repeating: 0, count: 10) + Data([255, 255]),
        let mapped = IPv4Address(bytes.suffix(4))
      {
        addresses = [.ipv4(mapped)]
      } else {
        addresses = [.ipv6(address)]
      }
    } else {
      return nil
    }
  }
}

final class ProviderRelaySockets: Sendable {
  static func directory(for token: String, count: Int, parent: URL) throws -> URL {
    let pathCapacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    let longest = Self.socketName(max(count - 1, 0)).utf8.count
    let available = pathCapacity - parent.path.utf8.count - longest - 2
    guard available >= 2, !parent.path.contains(":") else {
      throw ComposeError("temporary directory path is unsuitable for provider relay Unix sockets")
    }
    return parent.appendingPathComponent(String(token.prefix(min(24, available))))
  }

  static func socketName(_ index: Int) -> String { String(index, radix: 36) }

  static func unlinkSockets(in directory: URL, count: Int) {
    for index in 0..<count {
      unlinkSocket(at: directory.appendingPathComponent(socketName(index)))
    }
  }

  private static func unlinkSocket(at path: URL) {
    var attributes = stat()
    if lstat(path.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFSOCK {
      _ = unlink(path.path)
    }
  }

  private struct State {
    var listeners: [(NWListener, URL)] = []
    var connections: [UUID: ProviderRelayConnection] = [:]
    var enabled = false
  }

  private let directory: URL
  private let queue = DispatchQueue(label: "compose.provider-relay")
  private let cancellations = DispatchGroup()
  private let state = Mutex(State())

  init(directory: URL, routes: [ProviderLoopbackRoute]) throws {
    self.directory = directory
    do {
      for (index, route) in routes.enumerated() {
        try open(route, at: index)
      }
    } catch {
      close()
      throw error
    }
  }

  private func open(_ route: ProviderLoopbackRoute, at index: Int) throws {
    let path = directory.appendingPathComponent(Self.socketName(index))
    var attributes = stat()
    guard lstat(path.path, &attributes) == -1, errno == ENOENT else {
      throw ComposeError("cannot listen on the private socket for provider port \(route.port)")
    }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .unix(path: path.path)
    let listener = try NWListener(using: parameters)
    let ready = DispatchSemaphore(value: 0)
    let result = Mutex(false)
    cancellations.enter()
    listener.stateUpdateHandler = { [cancellations] state in
      switch state {
      case .ready:
        result.withLock { $0 = true }
        ready.signal()
      case .failed:
        result.withLock { $0 = false }
        ready.signal()
      case .cancelled:
        result.withLock { $0 = false }
        ready.signal()
        cancellations.leave()
      default:
        break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else {
        connection.cancel()
        return
      }
      self.accept(connection, route: route)
    }
    state.withLock { $0.listeners.append((listener, path)) }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + .seconds(5)) == .success,
      result.withLock({ $0 }), chmod(path.path, 0o600) == 0
    else {
      throw ComposeError("cannot listen on the private socket for provider port \(route.port)")
    }
  }

  private func accept(_ connection: NWConnection, route: ProviderLoopbackRoute) {
    let bridge = state.withLock { state -> ProviderRelayConnection? in
      guard state.enabled, state.connections.count < 256 else { return nil }
      let id = UUID()
      let bridge = ProviderRelayConnection(connection, route: route, queue: queue) { [weak self] in
        _ = self?.state.withLock { $0.connections.removeValue(forKey: id) }
      }
      state.connections[id] = bridge
      return bridge
    }
    if let bridge {
      bridge.start()
    } else {
      connection.cancel()
    }
  }

  func enable() {
    queue.sync {
      state.withLock { $0.enabled = !$0.listeners.isEmpty }
    }
  }

  func close() {
    let listeners = queue.sync {
      let closing = state.withLock { state in
        let closing = state
        state = State()
        return closing
      }
      for (listener, _) in closing.listeners { listener.cancel() }
      for connection in closing.connections.values { connection.close() }
      return closing.listeners
    }
    guard !listeners.isEmpty else { return }
    _ = cancellations.wait(timeout: .now() + .seconds(5))
    for (_, path) in listeners { Self.unlinkSocket(at: path) }
  }
}

private final class ProviderRelayConnection: Sendable {
  private enum State {
    case connecting(NWConnection?)
    case forwarding(NWConnection, halfCloses: Int)
    case closed
  }

  private let client: NWConnection
  private let route: ProviderLoopbackRoute
  private let queue: DispatchQueue
  private let finished: @Sendable () -> Void
  private let state = Mutex<State>(.connecting(nil))

  init(
    _ client: NWConnection, route: ProviderLoopbackRoute, queue: DispatchQueue,
    finished: @escaping @Sendable () -> Void
  ) {
    self.client = client
    self.route = route
    self.queue = queue
    self.finished = finished
  }

  func start() {
    client.stateUpdateHandler = { [weak self] state in
      switch state {
      case .failed, .cancelled: self?.close()
      default: break
      }
    }
    client.start(queue: queue)
    connect(0)
    queue.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in
      self?.close(connectingOnly: true)
    }
  }

  private func connect(_ index: Int) {
    guard route.addresses.indices.contains(index) else {
      close()
      return
    }
    let peer = NWConnection(host: route.addresses[index], port: route.upstream, using: .tcp)
    state.withLock { $0 = .connecting(peer) }
    peer.stateUpdateHandler = { [weak self, weak peer] state in
      guard let self, let peer else { return }
      self.peerChanged(state, peer: peer, index: index)
    }
    peer.start(queue: queue)
  }

  private func peerChanged(_ update: NWConnection.State, peer: NWConnection, index: Int) {
    switch update {
    case .ready:
      let started = state.withLock { state in
        guard case .connecting(let candidate) = state, candidate === peer else { return false }
        state = .forwarding(peer, halfCloses: 0)
        return true
      }
      guard started else { return }
      forward(client, to: peer)
      forward(peer, to: client)
    case .failed, .waiting, .cancelled:
      switch state.withLock({ $0 }) {
      case .connecting(let candidate) where candidate === peer:
        peer.cancel()
        connect(index + 1)
      case .forwarding(let candidate, _) where candidate === peer:
        close()
      default: break
      }
    default: break
    }
  }

  private var forwarding: Bool {
    state.withLock {
      if case .forwarding = $0 { return true }
      return false
    }
  }

  private func forward(_ source: NWConnection, to destination: NWConnection) {
    source.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
      [weak self] data, _, eof, error in
      guard let self, self.forwarding else { return }
      guard error == nil else {
        self.close()
        return
      }
      destination.send(
        content: data, contentContext: eof ? .finalMessage : .defaultMessage, isComplete: true,
        completion: .contentProcessed { [weak self] error in
          guard let self, self.forwarding else { return }
          if error != nil {
            self.close()
          } else if eof {
            let bothComplete = self.state.withLock { state in
              guard case .forwarding(let peer, let halfCloses) = state else { return false }
              state = .forwarding(peer, halfCloses: halfCloses + 1)
              return halfCloses == 1
            }
            if bothComplete { self.close() }
          } else {
            self.forward(source, to: destination)
          }
        })
    }
  }

  func close(connectingOnly: Bool = false) {
    let current = state.withLock { state in
      switch state {
      case .closed: return State.closed
      case .forwarding where connectingOnly: return State.closed
      default:
        let current = state
        state = .closed
        return current
      }
    }
    switch current {
    case .connecting(let peer):
      peer?.cancel()
    case .forwarding(let peer, _):
      peer.cancel()
    case .closed:
      return
    }
    client.cancel()
    finished()
  }
}
