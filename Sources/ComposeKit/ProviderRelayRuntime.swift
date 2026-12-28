import Darwin
import Foundation

extension Label {
  static let relayWorker = "com.docker.compose.apple.relay-worker"
}

struct ProviderRelaySetup {
  static let cachedImage = "nginx:alpine"
  static let imageDigest = "sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8"
  static let arm64Digest = "sha256:a8fb18930226142341addf4d27fec1a9960d21391d1240e3ece1a2b694624ec8"
  static let image = "docker.io/library/nginx@" + imageDigest
  static let configPath = "/etc/nginx/compose-relay.conf"

  let endpoints: [ProviderEndpoint]
  let gateway: String?
  let addresses: [String]

  var localEndpoints: [ProviderEndpoint] {
    endpoints.filter { $0.usesHostAlias(gateway: gateway) }
  }

  static func socketPath(_ port: UInt16) -> String {
    "/run/compose-relay-" + String(port, radix: 36)
  }

  var config: String {
    let servers = endpoints.map { endpoint in
      var target = "unix:" + Self.socketPath(endpoint.port)
      if !endpoint.usesHostAlias(gateway: gateway) {
        target = endpoint.target(gateway: gateway)
      }
      let directives: String
      if !endpoint.usesHostAlias(gateway: gateway), endpoint.hostname, !addresses.isEmpty {
        directives = "set $upstream \(target); proxy_pass $upstream;"
      } else {
        directives = "proxy_pass \(target);"
      }
      return "server { listen \(endpoint.port); listen [::]:\(endpoint.port); \(directives) }"
    }
    let resolver = addresses.isEmpty ? "" : "resolver \(addresses.joined(separator: " "));"
    return """
      daemon off;
      master_process off;
      error_log stderr;
      pid /tmp/compose-relay.pid;
      events { worker_connections 1024; }
      stream {
        proxy_connect_timeout 10s;
        proxy_half_close on;
        \(resolver)
        \(servers.joined(separator: "\n  "))
      }
      """
  }

  func imageReference(in engine: Engine) throws -> String {
    if let metadata = try engine.imageMetadata(Self.image), Self.matches(metadata) {
      return Self.image
    }
    if let metadata = try engine.imageMetadata(Self.cachedImage), Self.matches(metadata) {
      return Self.cachedImage
    }
    try engine.cli.run(["image", "pull", Self.image], .pull, .image(Self.image))
    return Self.image
  }

  private static func matches(_ metadata: Value) -> Bool {
    metadata["configuration"]["descriptor"]["digest"].string == imageDigest
  }
}

struct ProviderRelayRuntime: Codable {
  let token: UUID
  let parent: String
  let project: String
  let service: String
  let id: String
  let relay: String
  let endpoints: [String]

  private var projectFiles: URL { Project.runtimeFiles(project: project, id: id) }
  private var configFile: URL { stagedMountLocation(in: projectFiles, key: "relay-config") }
  private var lockFile: URL { projectFiles.appendingPathComponent("relay.lock") }

  private static func receipt(project: String, id: String) -> URL {
    Project.runtimeFiles(project: project, id: id).appendingPathComponent("relay.json")
  }

  init(project: String, service: String, id: String, relay: String, setup: ProviderRelaySetup) {
    token = UUID()
    let temp = ProcessInfo.processInfo.environment["TMPDIR"].flatMap { path in
      path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }
    parent = (temp ?? FileManager.default.temporaryDirectory).standardizedFileURL.path
    self.project = project
    self.service = service
    self.id = id
    self.relay = relay
    endpoints = setup.localEndpoints.map(\.message)
  }

  private func encode() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(self)
  }

  var identity: String {
    get throws { digest(String(decoding: try encode(), as: UTF8.self)) }
  }

  private func routes() throws -> [ProviderLoopbackRoute] {
    let parsed = try endpoints.map(ProviderEndpoint.init)
    let routes = parsed.compactMap(ProviderLoopbackRoute.init)
    guard !routes.isEmpty, routes.count == parsed.count,
      Set(routes.map(\.port)).count == routes.count
    else { throw ComposeError("invalid private provider relay routes") }
    return routes
  }

  private func directory(count: Int) throws -> URL {
    try ProviderRelaySockets.directory(
      for: token.uuidString.lowercased().replacingOccurrences(of: "-", with: ""),
      count: count, parent: URL(fileURLWithPath: parent, isDirectory: true))
  }

  func install(_ setup: ProviderRelaySetup) throws {
    let directory = try directory(count: endpoints.count)
    guard mkdir(directory.path, 0o700) == 0 else {
      throw ComposeError(
        "cannot reserve private provider relay sockets: \(String(cString: strerror(errno)))")
    }
    let owner = directory.appendingPathComponent("owner")
    do {
      try RuntimeFile(location: owner, contents: Data(token.uuidString.utf8), mode: 0o600).install()
      try installFiles(setup)
    } catch {
      _ = unlink(owner.path)
      _ = rmdir(directory.path)
      throw error
    }
  }

  private func installFiles(_ setup: ProviderRelaySetup) throws {
    try RuntimeFile(location: configFile, contents: Data(setup.config.utf8), mode: 0o644).install()
    try RuntimeFile(
      location: Self.receipt(project: project, id: id), contents: encode(), mode: 0o600
    ).install()
  }

  private func ownsDirectory(_ directory: URL) -> Bool {
    var attributes = stat()
    return lstat(directory.path, &attributes) == 0
      && attributes.st_mode & S_IFMT == S_IFDIR && attributes.st_mode & 0o777 == 0o700
      && attributes.st_uid == getuid()
      && (try? Data(contentsOf: directory.appendingPathComponent("owner")))
        == Data(token.uuidString.utf8)
  }

  func discard() {
    guard let routes = try? routes(), let directory = try? directory(count: routes.count),
      ownsDirectory(directory)
    else { return }
    let fd = open(lockFile.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    let deadline = DispatchTime.now() + .seconds(5)
    let settle = DispatchSemaphore(value: 0)
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK, DispatchTime.now() < deadline else { return }
      _ = settle.wait(timeout: .now() + .milliseconds(50))
    }
    guard ownsDirectory(directory) else { return }
    ProviderRelaySockets.unlinkSockets(in: directory, count: routes.count)
    _ = unlink(directory.appendingPathComponent("owner").path)
    _ = rmdir(directory.path)
  }

  func mounts() throws -> [String] {
    let ports = try routes().map(\.port)
    let dir = try directory(count: ports.count)
    guard !configFile.path.contains(":") else {
      throw ComposeError("invalid provider relay configuration path")
    }
    return ["--volume", "\(configFile.path):\(ProviderRelaySetup.configPath):ro"]
      + ports.enumerated().flatMap { index, port in
        let socket = dir.appendingPathComponent(ProviderRelaySockets.socketName(index))
        return ["--volume", "\(socket.path):\(ProviderRelaySetup.socketPath(port)):ro"]
      }
  }

  func owns(_ record: ContainerRecord) throws -> Bool {
    guard record.id == id, record.labels[Label.relay] == relay,
      try record.labels[Label.relayWorker] == identity, matchesImage(record)
    else { return false }
    if let owner = record.labels[Label.modelOwner], let route = endpoints.first {
      return record.project == nil && record.service == nil && endpoints.count == 1
        && owner == ModelRelay.owner(project: project, consumer: service, route: route)
    }
    return record.project == project && record.service == service
  }

  func matchesImage(_ record: ContainerRecord) -> Bool {
    [ProviderRelaySetup.imageDigest, ProviderRelaySetup.arm64Digest].contains(record.imageDigest)
  }

  static func load(project: String, id: String) throws -> Self {
    let data = try Data(contentsOf: receipt(project: project, id: id))
    let runtime = try JSONDecoder().decode(Self.self, from: data)
    guard runtime.project == project, runtime.id == id else {
      throw ComposeError("private provider relay receipt belongs to another container")
    }
    return runtime
  }

  func live() -> Bool {
    let fd = open(lockFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == -1, errno == EWOULDBLOCK,
      let routes = try? routes(), let directory = try? directory(count: routes.count),
      ownsDirectory(directory)
    else { return false }
    return routes.indices.allSatisfy { index in
      var attributes = stat()
      let path = directory.appendingPathComponent(ProviderRelaySockets.socketName(index)).path
      return lstat(path, &attributes) == 0 && attributes.st_mode & S_IFMT == S_IFSOCK
    }
  }

  func start(in engine: Engine, create: () throws -> Void = {}) throws {
    let child = try Compose.worker(["__provider_relay", project, id, identity])
    let ready = Pipe()
    let resume = Pipe()
    child.standardOutput = ready
    child.standardInput = resume
    let writer = resume.fileHandleForWriting
    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
    try engine.cli.admitWatchCommand { try child.run() }
    var started = false
    defer {
      try? writer.close()
      if !started { child.waitUntilExit() }
    }
    func received() throws {
      let output = ready.fileHandleForReading
      guard output.readData(ofLength: 1) == Data([1]) else {
        let detail = String(decoding: output.readDataToEndOfFile(), as: UTF8.self)
        throw ComposeError(detail.isEmpty ? "private provider relay \(id) did not start" : detail)
      }
    }
    try received()
    try create()
    try engine.cli.report(.start, .container(id)) {
      try engine.cli.admitWatchCommand { try writer.write(contentsOf: Data([1])) }
      try writer.close()
      try received()
    }
    started = true
  }

  static func run(_ arguments: [String]) -> Int32 {
    _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
    do {
      guard arguments.count == 4 else {
        throw ComposeError("invalid private provider relay request")
      }
      let runtime = try load(project: arguments[1], id: arguments[2])
      guard try runtime.identity == arguments[3] else {
        throw ComposeError("private provider relay worker identity changed")
      }
      return try runtime.run()
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
      try? FileHandle.standardOutput.write(contentsOf: Data([0]) + Data(detail.utf8))
      return 1
    }
  }

  private func run() throws -> Int32 {
    let fd = open(lockFile.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ComposeError("cannot open private provider relay lock") }
    defer { close(fd) }
    let poll = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + .seconds(15)
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK, DispatchTime.now() < deadline else {
        throw ComposeError("another worker owns private provider relay \(id)")
      }
      _ = poll.wait(timeout: .now() + .milliseconds(100))
    }
    let routes = try routes()
    let directory = try directory(count: routes.count)
    guard ownsDirectory(directory) else {
      throw ComposeError("private provider relay \(id) lost its reserved socket directory")
    }
    ProviderRelaySockets.unlinkSockets(in: directory, count: routes.count)
    let sockets = try ProviderRelaySockets(directory: directory, routes: routes)
    defer { sockets.close() }
    let output = FileHandle.standardOutput
    try output.write(contentsOf: Data([1]))
    guard FileHandle.standardInput.readData(ofLength: 1) == Data([1]) else { return 0 }
    let cli = AppleCLI()
    guard let created = try cli.inventory().first(where: { $0.id == id }), try owns(created),
      matchesImage(created), !created.running
    else { throw ComposeError("private provider relay \(id) changed before startup") }

    let child = try cli.process(["start", "--attach", id])
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    try child.run()
    defer {
      if child.isRunning { child.terminate() }
      child.waitUntilExit()
    }
    let startDeadline = DispatchTime.now() + .seconds(30)
    while child.isRunning {
      if let running = try cli.inventory().first(where: { $0.id == id }),
        created.isSameContainer(as: running), running.running
      {
        sockets.enable()
        try output.write(contentsOf: Data([1]))
        try output.close()
        child.waitUntilExit()
        return cli.terminationCode(child)
      }
      guard DispatchTime.now() < startDeadline else { break }
      _ = poll.wait(timeout: .now() + .milliseconds(100))
    }
    throw ComposeError("could not start private provider relay \(id). Check container logs \(id)")
  }
}

extension Engine {
  func startExistingProviderRelay(_ record: ContainerRecord) throws {
    guard !cli.dryRun, record.labels[Label.relayWorker] != nil else {
      try cli.run(["start", record.id], .start, .container(record.id))
      return
    }
    let runtime = try ProviderRelayRuntime.load(project: project.name, id: record.id)
    guard try runtime.owns(record), runtime.matchesImage(record) else {
      throw ComposeError("private provider relay \(record.id) changed before startup")
    }
    try prepareExistingHosts(record)
    try runtime.start(in: self)
  }
}
