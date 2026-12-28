import Darwin
import Foundation
import Testing

struct ParallelCLITests {
  @Test(arguments: ["pull", "build"])
  func refillsAvailableSlotsWhileAnotherServiceIsBusy(_ command: String) throws {
    let arguments = command == "build" ? ["--parallel", "2", command] : [command]
    let fixture = try ParallelFixture(arguments, limit: command == "build" ? "1" : "2")
    defer { fixture.close() }
    try fixture.expectStarted(["a", "b"])
    try fixture.release("b")
    try fixture.expectStarted(["c"])
    try fixture.release("c")
    try fixture.release("a")
    try fixture.expectExit(0)
  }

  @Test(arguments: ["build", "stop", "kill"])
  func independentWorkProceedsWhileDependenciesWait(_ command: String) throws {
    let fixture = try ParallelFixture([command], dependency: true)
    defer { fixture.close() }
    let first = command == "build" ? "a" : "b"
    let last = command == "build" ? "b" : "a"
    try fixture.expectStarted([first, "c"])
    try fixture.release("c")
    try fixture.expectIdle()
    try fixture.release(first)
    try fixture.expectStarted([last])
    try fixture.release(last)
    try fixture.expectExit(0)
  }

  @Test func serializesBuildsThatWriteTheSameTag() throws {
    let fixture = try ParallelFixture(["build"], sameTag: true)
    defer { fixture.close() }
    try fixture.expectStarted(["a", "c"])
    try fixture.release("c")
    try fixture.expectIdle()
    try fixture.release("a")
    try fixture.expectStarted(["b"])
    try fixture.release("b")
    try fixture.expectExit(0)
  }

  @Test func parallelStartLetsReplicasOverlapAndGatesTheDependent() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "start"], dependency: true, stopped: true, replica: true)
    defer { fixture.close() }
    try fixture.expectStarted(["A", "X"])
    try fixture.release("a")
    try fixture.expectStarted(["C"])
    try fixture.release("c")
    try fixture.expectIdle()
    try fixture.release("x")
    try fixture.expectStarted(["B"])
    try fixture.release("b")
    try fixture.expectExit(0)
  }

  @Test func restartStartsPrerequisitesBeforeStoppingDependents() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "restart"], dependency: true, lifecycle: true)
    defer { fixture.close() }
    try fixture.expectStarted(["a", "c"])
    try fixture.release("a")
    try fixture.expectStarted(["A"])
    try fixture.release("a")
    try fixture.expectStarted(["b"])
    try fixture.release("b")
    try fixture.expectStarted(["B"])
    try fixture.release("b")
    try fixture.release("c")
    try fixture.expectStarted(["C"])
    try fixture.release("c")
    try fixture.expectExit(0)
  }

  @Test func upStartsIndependentServicesWhileADependentWaits() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "up", "-d", "--no-recreate"], dependency: true, stopped: true)
    defer { fixture.close() }
    try fixture.expectStarted(["A", "C"])
    try fixture.release("a")
    try fixture.expectStarted(["B"])
    try fixture.release("b")
    try fixture.release("c")
    try fixture.expectExit(0)
  }

  @Test func upStartsReplicasTogetherWhenOnlyOneServiceIsSelected() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "up", "-d", "--no-recreate", "--scale", "a=2", "a"],
      stopped: true, replica: true)
    defer { fixture.close() }
    try fixture.expectStarted(["A", "X"])
    try fixture.release("a")
    try fixture.release("x")
    try fixture.expectExit(0)
  }

  @Test func failedPrerequisiteDoesNotStartTheDependent() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "start"], dependency: true, stopped: true)
    defer { fixture.close() }
    try fixture.expectStarted(["A", "C"])
    try fixture.release("a", status: 37)
    try fixture.expectIdle()
    try fixture.release("c")
    try fixture.expectExit(37)
  }

  @Test func aCompletingServiceReleasesItsPortBeforeAnotherStart() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "start"], stopped: true, completion: true)
    defer { fixture.close() }
    try fixture.expectStarted(["A"])
    try fixture.release("a")
    try fixture.expectStarted(["B", "C"])
    try fixture.release("b")
    try fixture.release("c")
    try fixture.expectExit(0)
  }

  @Test func downGatesDependencyRemovalUntilTheDependentIsDeleted() throws {
    let fixture = try ParallelFixture(
      ["--parallel", "2", "down"], dependency: true, lifecycle: true)
    defer { fixture.close() }
    try fixture.expectStarted(["b", "c"])
    try fixture.release("b")
    try fixture.expectStarted(["2"])
    try fixture.release("b")
    try fixture.expectStarted(["a"])
    try fixture.release("c")
    try fixture.expectStarted(["3"])
    try fixture.release("c")
    try fixture.release("a")
    try fixture.expectStarted(["1"])
    try fixture.release("a")
    try fixture.expectExit(0)
  }

  @Test func lifecycleSerialLimitAndDryRunKeepThePlannedOrder() throws {
    let serial = try ParallelFixture(["--parallel", "1", "start"], stopped: true)
    defer { serial.close() }
    for name in ["a", "b", "c"] {
      try serial.expectStarted([name.uppercased()])
      try serial.release(name)
    }
    try serial.expectExit(0)

    let preview = try ParallelFixture(["--parallel", "2", "--dry-run", "start"], stopped: true)
    defer { preview.close() }
    let output = try preview.expectExit(0)
    #expect(
      output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("[dry-run]") }
        == ["a", "b", "c"].map { "[dry-run] container start \(preview.project)-\($0)-1" })
  }

  @Test func reportsTheFirstPlannedErrorWhenFailuresArriveInReverseOrder() throws {
    let fixture = try ParallelFixture(["--parallel=2", "pull"])
    defer { fixture.close() }
    try fixture.expectStarted(["a", "b"])
    try fixture.release("b", status: 29)
    try fixture.expectIdle()
    try fixture.release("a", status: 27)
    try fixture.expectExit(27)
  }

  @Test func explicitSerialLimitOverridesInvalidEnvironment() throws {
    let fixture = try ParallelFixture(["--parallel", "1", "pull"], limit: "invalid")
    defer { fixture.close() }
    for name in ["a", "b", "c"] {
      try fixture.expectStarted([name])
      try fixture.release(name)
    }
    try fixture.expectExit(0)
  }
}

private struct ParallelFixture {
  let directory: URL
  let project = "lifecycle-" + UUID().uuidString.prefix(12).lowercased()
  let process = Process()
  let finished = DispatchSemaphore(value: 0)
  private let started: FileHandle
  private let gates: [String: FileHandle]
  private let diagnostics = Pipe()

  init(
    _ arguments: [String], limit: String? = nil, dependency: Bool = false, sameTag: Bool = false,
    stopped: Bool = false, replica: Bool = false, lifecycle: Bool = false, completion: Bool = false
  ) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    directory = root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    func fifo(_ name: String) throws -> FileHandle {
      let path = root.appendingPathComponent(name).path
      try #require(mkfifo(path, 0o600) == 0)
      let fd = open(path, O_RDWR | O_CLOEXEC)
      try #require(fd >= 0)
      return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    started = try fifo("started")
    let names = ["a", "b", "c"] + (replica ? ["x"] : [])
    gates = try Dictionary(uniqueKeysWithValues: names.map { ($0, try fifo("release-" + $0)) })
    let model = """
      services:
        a: {image: '\(sameTag ? "shared" : "a:1")', build: ., network_mode: none}
        b: {image: '\(sameTag ? "docker.io/library/shared:latest" : "b:1")', build: ., network_mode: none\(dependency ? ", depends_on: {a: {condition: service_started, restart: true}}" : "")}
        c: {image: 'c:1', build: ., network_mode: none\(completion ? ", depends_on: {a: {condition: service_completed_successfully}}" : "")}
      """
    try model.write(
      to: root.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
    try "FROM scratch\n".write(
      to: root.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
    let backend = root.appendingPathComponent("container")
    try Self.backend.write(to: backend, atomically: true, encoding: .utf8)
    try #require(chmod(backend.path, 0o700) == 0)
    process.executableURL = try composeExecutable()
    process.currentDirectoryURL = root
    process.arguments = ["-p", project, "-f", "compose.yaml"] + arguments
    var environment = [
      "PATH": root.path + ":/usr/bin:/bin", "HOME": root.path, "CFFIXED_USER_HOME": root.path,
      "TMPDIR": root.path,
      "TEST_PROJECT": project, "TEST_REPLICAS": names.joined(separator: " "),
      "TEST_STATE": stopped ? "stopped" : "running", "TEST_LIFECYCLE": lifecycle ? "1" : "0",
      "TEST_COMPLETION": completion ? "1" : "0",
    ]
    environment["COMPOSE_PARALLEL_LIMIT"] = limit
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = diagnostics
    process.terminationHandler = { [finished] _ in finished.signal() }
    try process.run()
  }

  func expectStarted(_ expected: Set<String>) throws {
    var actual = Set<String>()
    for _ in expected {
      try #require(try ready(timeout: 15_000), "Missing worker for \(expected.subtracting(actual))")
      let data = try #require(try started.read(upToCount: 1))
      actual.insert(String(decoding: data, as: UTF8.self))
    }
    try #require(actual == expected)
    try expectIdle()
  }

  func expectIdle() throws {
    try #require(try !ready(timeout: 200), "A worker started before its prerequisites finished")
  }

  private func ready(timeout: Int32) throws -> Bool {
    var descriptor = pollfd(fd: started.fileDescriptor, events: Int16(POLLIN), revents: 0)
    let result = poll(&descriptor, 1, timeout)
    try #require(result >= 0)
    return result > 0
  }

  func release(_ name: String, status: Int = 0) throws {
    let gate = try #require(gates[name])
    try gate.write(contentsOf: Data("\(status)\n".utf8))
  }

  @discardableResult
  func expectExit(_ code: Int32) throws -> String {
    try #require(finished.wait(timeout: .now() + .seconds(15)) == .success)
    let data = try diagnostics.fileHandleForReading.readToEnd() ?? Data()
    let output = String(decoding: data, as: UTF8.self)
    #expect(process.terminationStatus == code, Comment(rawValue: output))
    #expect(try !ready(timeout: 0))
    return output
  }

  func close() {
    if process.isRunning { process.terminate() }
    for name in gates.keys { try? release(name, status: 95) }
    try? FileManager.default.removeItem(at: directory)
  }

  private static let backend = #"""
    #!/bin/sh
    set -eu
    action=$1
    case "$action" in
      list)
        printf '['
        sep=
        for name in $TEST_REPLICAS; do
          [ ! -f "deleted-$name" ] || continue
          service=$name
          index=1
          if [ "$name" = x ]; then service=a; index=2; fi
          state=$TEST_STATE
          if [ -f "state-$name" ]; then state=$(cat "state-$name"); fi
          published= started_at=
          if [ "$TEST_COMPLETION" = 1 ]; then
            case "$name" in a|b) published=',"publishedPorts":[{"hostPort":44080}]' ;; esac
            case "$state" in running|exited) started_at=',"startedDate":"2026-01-01T01:00:00Z"' ;; esac
          fi
          printf '%s{"id":"%s-%s-%s","configuration":{"labels":{"com.docker.compose.project":"%s","com.docker.compose.service":"%s","com.docker.compose.container-number":"%s","com.docker.compose.config-hash":"fixture"}%s},"status":{"state":"%s"%s}}' "$sep" "$TEST_PROJECT" "$service" "$index" "$TEST_PROJECT" "$service" "$index" "$published" "$state" "$started_at"
          sep=,
        done
        printf ']'
        exit 0 ;;
      build)
        while [ "$1" != --tag ]; do shift; done
        target=$2 ;;
      image)
        if [ "$2" = inspect ]; then
          printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[{"platform":{"os":"linux","architecture":"arm64"}}]}]' 1
          exit 0
        fi
        for target do :; done ;;
      network|volume) printf '[]'; exit 0 ;;
      start|stop|kill|delete) for target do :; done ;;
      *) exit 93 ;;
    esac
    case "$target" in
      a:1|shared|"$TEST_PROJECT-a-1") name=a; begin=A; removing=1 ;;
      b:1|docker.io/library/shared:latest|"$TEST_PROJECT-b-1") name=b; begin=B; removing=2 ;;
      c:1|"$TEST_PROJECT-c-1") name=c; begin=C; removing=3 ;;
      "$TEST_PROJECT-a-2") name=x; begin=X; removing=4 ;;
      *) exit 94 ;;
    esac
    case "$action" in
      start) event=$begin ;;
      delete) event=$removing ;;
      *) event=$name ;;
    esac
    if [ "$action" = start ] && [ "$TEST_COMPLETION" = 1 ] && [ "$name" = a ]; then
      printf running >"state-$name.new"; mv "state-$name.new" "state-$name"
    fi
    printf %s "$event" >started
    read -r code <"release-$name"
    if [ "$action" = start ] && [ "$TEST_COMPLETION" = 1 ] && [ "$name" = a ]; then
      printf exited >"state-$name.new"; mv "state-$name.new" "state-$name"
    fi
    if [ "$code" = 0 ] && [ "$TEST_LIFECYCLE" = 1 ]; then
      case "$action" in
        start) printf running >"state-$name.new"; mv "state-$name.new" "state-$name" ;;
        stop) printf stopped >"state-$name.new"; mv "state-$name.new" "state-$name" ;;
        delete) touch "deleted-$name" ;;
      esac
    fi
    exit "$code"
    """#
}
