import Darwin
import Foundation
import Testing

struct ProviderTests {
  @Test func removingProviderFixturesReleasesAttachedWorkersAndListeners() throws {
    let unrelated = try startUnrelatedFixtureProcess()
    defer { unrelated.stop() }

    for outcome in ["success", "failure", "cancel", "lost-directory"] {
      let fixture = try ProviderFixture()
      defer { fixture.remove() }
      let hook = outcome == "failure" ? "    post_start: [{command: [fail]}]" : ""
      try fixture.write(
        """
        services:
          web:
            image: alpine:web
            network_mode: none
        \(hook)
        """)
      let ready = fixture.directory.appendingPathComponent("listener-ready")
      if outcome == "lost-directory" {
        try #require(mkfifo(ready.path, 0o600) == 0)
      }
      try fixture.put(
        #"""
        use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
        use IO::Socket::INET;
        alarm 30;
        my $socket = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0,
                                          Proto => "tcp", Listen => 1) or die $!;
        my $observer = int($ARGV[0]);
        my $supervisor = int(qx{/bin/ps -p $observer -o ppid=});
        sysopen my $ready, 'listener-ready.new', O_CREAT | O_EXCL | O_WRONLY, 0600 or die $!;
        print $ready join(" ", $socket->sockport, $$, getppid(), $observer, $supervisor), "\n";
        close $ready or die $!;
        rename 'listener-ready.new', 'listener-ready' or die $!;
        open my $gate, '<&=3' or die $!;
        my $fifo = $ARGV[1];
        while (-p $fifo) {
          my $readable = '';
          vec($readable, fileno($gate), 1) = 1;
          last if select($readable, undef, undef, 1) > 0 && defined scalar <$gate>;
        }
        """#, in: "listen.pl")
      let client = try fixture.command(outcome == "cancel" ? ["up"] : ["up", "-d"])
      client.standardOutput = FileHandle.nullDevice
      client.standardError = FileHandle.nullDevice
      let finished = DispatchSemaphore(value: 0)
      client.terminationHandler = { _ in finished.signal() }
      let cleanupDeadline = ContinuousClock.now + .seconds(29)
      try client.run()
      defer {
        if client.isRunning { kill(client.processIdentifier, SIGKILL) }
        client.waitUntilExit()
      }
      let poll = DispatchSemaphore(value: 0)
      let deadline = DispatchTime.now() + .seconds(15)
      func published() -> Bool {
        var info = stat()
        return lstat(ready.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
      }
      while !published() && DispatchTime.now() < deadline {
        _ = poll.wait(timeout: .now() + .milliseconds(20))
      }
      try #require(published())
      let message = try String(contentsOf: ready, encoding: .utf8)
      let fields = message.split(whereSeparator: \.isWhitespace)
      let port = try #require(fields.first.flatMap { UInt16($0) })
      let workers = fields.dropFirst().compactMap { pid_t($0) }
      try #require(port > 0 && fields.count == 5 && Set(workers).count == 4)
      try #require(workers.allSatisfy { $0 > 1 && kill($0, 0) == 0 })
      try #require(unrelated.pollExit() == nil)
      let exits = DispatchGroup()
      let monitors = workers.map { pid in
        let monitor = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit)
        exits.enter()
        monitor.setEventHandler { exits.leave() }
        monitor.activate()
        return monitor
      }
      defer { for monitor in monitors { monitor.cancel() } }
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      try #require(fd >= 0)
      defer { close(fd) }
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      address.sin_port = port.bigEndian
      func bindListener() -> Int32 {
        withUnsafePointer(to: &address) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
      try #require(bindListener() == -1 && errno == EADDRINUSE)
      if outcome == "cancel" {
        try #require(kill(client.processIdentifier, SIGKILL) == 0)
      }
      try #require(finished.wait(timeout: .now() + 15) == .success)
      switch outcome {
      case "success", "lost-directory": #expect(client.terminationStatus == 0)
      case "cancel": #expect(client.terminationReason == .uncaughtSignal)
      default: #expect(client.terminationStatus == 93)
      }
      if outcome == "lost-directory" {
        let gate = try FileHandle(
          forUpdating: fixture.directory.appendingPathComponent("\(fixture.name)-web-1.fifo"))
        defer { try? gate.close() }
        try FileManager.default.removeItem(at: fixture.directory)
        if exits.wait(timeout: .now() + 5) != .success {
          Issue.record("Attached workers survived removal of the provider directory")
          try gate.write(contentsOf: Data("teardown\n".utf8))
        }
      } else {
        fixture.signalAttachedWorkers()
      }
      try #require(exits.wait(timeout: .now() + 10) == .success)
      if outcome != "lost-directory" {
        try FileManager.default.removeItem(at: fixture.directory)
      }
      #expect(bindListener() == 0)
      #expect(ContinuousClock.now < cleanupDeadline, "Cleanup exceeded the fixture watchdog budget")
      #expect(try unrelated.pollExit() == nil)
      #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }
  }

  @Test(arguments: [false, true])
  func removingProviderFixturesReleasesTheStandardAttachedReader(_ lostDirectory: Bool) throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {web: {image: 'alpine:web', network_mode: none}}")
    try fixture.succeed(["create", "web"])

    let id = "\(fixture.name)-web-1"
    let attached = Process()
    attached.executableURL = fixture.directory.appendingPathComponent("container")
    attached.arguments = ["start", "--attach", id]
    attached.standardInput = FileHandle.nullDevice
    attached.standardOutput = FileHandle.nullDevice
    attached.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    attached.terminationHandler = { _ in finished.signal() }
    try attached.run()
    defer {
      if attached.isRunning { kill(attached.processIdentifier, SIGKILL) }
      attached.waitUntilExit()
    }

    func runningRecord() -> Bool {
      (try? fixture.contents("records/\(id).json").contains(#""state":"running""#)) ?? false
    }
    let ready = DispatchSemaphore(value: 0)
    let deadline = DispatchTime.now() + .seconds(5)
    while !runningRecord() && DispatchTime.now() < deadline {
      _ = ready.wait(timeout: .now() + .milliseconds(20))
    }
    try #require(runningRecord() && attached.isRunning)
    if lostDirectory {
      try FileManager.default.removeItem(at: fixture.directory)
    } else {
      fixture.signalAttachedWorkers()
    }
    try #require(finished.wait(timeout: .now() + 5) == .success)
    if !lostDirectory {
      try FileManager.default.removeItem(at: fixture.directory)
    }
    #expect(attached.terminationReason == .exit && attached.terminationStatus == 0)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
  }

  @Test func stoppingProviderWithAnAbandonedGateDoesNotBlock() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {web: {image: 'alpine:web', network_mode: none}}")
    try fixture.succeed(["create", "web"])
    let id = "\(fixture.name)-web-1"
    try checkAbandonedFixtureGate(
      in: fixture.directory, gate: "\(id).fifo", command: ["stop", id])
  }

  @Test func provisionsSelectedDependenciesAndReusesUnchangedConsumers() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database:
          provider:
            type: fixture
            options:
              region: ["west", "east coast"]
              ignored: unused
        unrelated: {provider: {type: fixture}}
        web:
          image: alpine:web
          network_mode: none
          depends_on: [database]
          environment: {ZONE: user-value}
      """)
    let initial = try fixture.succeed(["up", "--wait", "web"])
    #expect(initial.error.contains("overrides environment variable ZONE"))
    let first = try fixture.actions()
    #expect(
      first == [
        "provider up --project-name=\(fixture.name) --region=west --region=east coast database",
        "create \(fixture.name)-web-1", "start \(fixture.name)-web-1",
      ])
    let injection = try fixture.contents("environment")
    #expect(injection == "DATABASE_URL=west=1\nHOSTNAME=\(fixture.name)-web-1\nZONE=provider\n")
    #expect(try fixture.contents("service-config").contains("\"type\":\"fixture\""))

    try fixture.clearActions()
    try fixture.succeed(["up", "-d", "--no-deps", "web"])
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["up", "-d", "web"])
    #expect(try fixture.actions() == [first[0]])

    try fixture.clearActions()
    try fixture.put("west=2", in: "endpoint")
    try fixture.succeed(["up", "-d", "web"])
    #expect(
      try fixture.actions() == [
        first[0], "stop \(fixture.name)-web-1", "delete \(fixture.name)-web-1",
        "create \(fixture.name)-web-1", "start \(fixture.name)-web-1",
      ])
    #expect(
      try fixture.contents("environment")
        == "DATABASE_URL=west=2\nHOSTNAME=\(fixture.name)-web-1\nZONE=provider\n")

    try fixture.clearActions()
    try fixture.succeed(["stop", "web"])
    try fixture.succeed(["stop", "database"])
    #expect(
      try fixture.actions() == [
        "stop \(fixture.name)-web-1", "provider stop --project-name=\(fixture.name) database",
      ])
    try fixture.clearActions()
    try fixture.succeed(["down", "database"])
    #expect(
      try fixture.actions() == [
        "delete \(fixture.name)-web-1", "provider down --project-name=\(fixture.name) database",
      ])
  }

  @Test func appliesCollidingEnvironmentValuesInProviderDependencyOrder() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        zeta: {provider: {type: fixture}}
        alpha: {provider: {type: fixture}, depends_on: [zeta]}
        web:
          image: alpine:web
          network_mode: none
          depends_on: [alpha, zeta]
          environment: {ZONE: null, ZETA_URL: configured, ALPHA_URL: ""}
      """)
    let result = try fixture.succeed(
      ["up", "-d", "web"], environment: ["PROVIDER_MODE": "collision"])
    #expect(result.error.contains("provider zeta overrides environment variable ZONE"))
    #expect(result.error.contains("provider alpha overrides environment variable ZETA_URL"))
    #expect(
      try fixture.contents("environment")
        == "ALPHA_URL=west=1\nHOSTNAME=\(fixture.name)-web-1\nZETA_URL=alpha-override\nZONE=alpha\n"
    )
    try fixture.succeed(["down"])
  }

  @Test func removesOptionalProviderVariablesWhenItsProfileIsDisabled() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {profiles: [data], provider: {type: fixture}}
        middle:
          image: alpine:web
          network_mode: none
          depends_on:
            database: {condition: service_started, required: false}
          environment: {ZONE: configured}
        web:
          image: alpine:web
          network_mode: none
          depends_on: [middle]
      """)
    try fixture.succeed(["--profile", "data", "up", "-d", "web"])
    let middle = "\(fixture.name)-middle-1"
    let web = "\(fixture.name)-web-1"
    #expect(
      try fixture.contents("environment-\(middle)")
        == "DATABASE_URL=west=1\nHOSTNAME=\(middle)\nZONE=provider\n")
    #expect(try fixture.contents("environment-\(web)") == "HOSTNAME=\(web)\n")

    try fixture.clearActions()
    try fixture.succeed(["--profile", "data", "up", "-d", "--no-deps", "middle"])
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["up", "-d", "web"])
    #expect(
      try fixture.actions() == [
        "stop \(middle)", "delete \(middle)", "create \(middle)", "start \(middle)",
      ])
    #expect(
      try fixture.contents("environment-\(middle)") == "HOSTNAME=\(middle)\nZONE=configured\n")
    #expect(try fixture.contents("environment-\(web)") == "HOSTNAME=\(web)\n")
    try fixture.succeed(["--profile", "data", "down"])
  }

  @Test func configAndDryRunNeverExecuteProviderAndDotEnvCannotInstallIt() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let absent = fixture.directory.appendingPathComponent("absent").path
    let provider = fixture.directory.appendingPathComponent("docker/cli-plugins/docker-fixture")
    let bare = fixture.directory.appendingPathComponent("fixture")
    try FileManager.default.copyItem(at: provider, to: bare)
    try fixture.put(
      """
      COMPOSE_PROVIDER_EXECUTABLES='{"fixture":"\(bare.path)"}'
      DOCKER_CONFIG=\(fixture.directory.path)/docker
      """, in: ".env")
    let config = try fixture.succeed(["config"], environment: ["DOCKER_CONFIG": absent])
    #expect(config.output.contains("type: fixture"))
    let preview = try fixture.succeed(
      ["--dry-run", "up", "-d"], environment: ["DOCKER_CONFIG": absent])
    #expect(preview.error.contains("[dry-run] provider fixture up database"))
    let blocked = try fixture.invoke(["up", "-d"], environment: ["DOCKER_CONFIG": absent])
    #expect(blocked.status != 0)
    #expect(blocked.error.contains("no installed docker-fixture plugin"))
    #expect(try fixture.actions().isEmpty)
    let mapping = "{\"fixture\":\"\(bare.path)\"}"
    try fixture.succeed(
      ["-p", "different", "up", "-d"],
      environment: ["DOCKER_CONFIG": absent, "COMPOSE_PROVIDER_EXECUTABLES": mapping])
    #expect(try fixture.actions() == ["provider up --project-name=different database"])
    try fixture.clearActions()
    let host = ["DOCKER_CONFIG": absent, "COMPOSE_PROVIDER_EXECUTABLES": mapping]
    try fixture.succeed(["-p", "other-project", "down"], environment: host)
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["-p", "different", "down"], environment: host)
    #expect(try fixture.actions() == ["provider down --project-name=different database"])
  }

  @Test func forwardsScalarAndRepeatedOptionsWhenMetadataOnlyAdvertisesStop() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database:
          provider:
            type: fixture
            options:
              region: west
              retries: [1, 2]
              secure: true
      """)
    let host = ["PROVIDER_MODE": "stop-only-metadata"]
    try fixture.succeed(["up", "-d"], environment: host)
    try fixture.succeed(["stop", "database"], environment: host)
    try fixture.succeed(["down"], environment: host)
    #expect(
      try fixture.actions()
        == ["up", "stop", "down"].map {
          "provider \($0) --project-name=\(fixture.name) --region=west --retries=1 --retries=2 --secure=true database"
        })
  }

  @Test func rejectsUnsafeOptionsAndProviderFailuresBeforeStartingConsumers() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    for type in ["/bin/sh", "../fixture", "compose", "Compose"] {
      try fixture.write("services: {database: {provider: {type: '\(type)'}}}")
      let result = try fixture.invoke(["up", "-d"])
      #expect(result.status != 0 && result.error.contains("invalid provider type"))
    }
    try fixture.write("services: {'--help': {provider: {type: fixture}}}")
    let name = try fixture.invoke(["up", "-d"])
    #expect(name.status != 0 && name.error.contains("invalid provider service name"))
    try fixture.write(
      "services: {database: {provider: {type: fixture, options: {project-name: other}}}}")
    let reserved = try fixture.invoke(["up", "-d"])
    #expect(reserved.status != 0 && reserved.error.contains("invalid provider option"))
    #expect(try fixture.actions().isEmpty)

    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web: {image: 'alpine:web', network_mode: none, depends_on: [database]}
      """)
    let required = try fixture.invoke(["up", "-d"], environment: ["PROVIDER_MODE": "required"])
    #expect(required.status != 0 && required.error.contains("missing required provider option"))
    #expect(try fixture.actions().isEmpty)
    for (mode, detail) in [
      ("bad-json", "invalid provider JSON message"),
      ("bad-environment", "invalid setenv message"),
      ("unknown-message", "unsupported provider message type other-message"),
      ("bad-endpoint", "invalid publish-endpoint message"),
      ("error", "resource rejected"),
      ("nonzero", "exited with status 23"),
    ] {
      try fixture.clearActions()
      let result = try fixture.invoke(["up", "-d"], environment: ["PROVIDER_MODE": mode])
      #expect(result.status != 0 && result.error.contains(detail))
      if mode == "nonzero" { #expect(result.status == 23) }
      #expect(try fixture.actions().count == 1)
    }
  }

  @Test func distributesOnlyImagesForProvidersThatAdvertisePull() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web: {image: 'alpine:web', provider: {type: fixture}}
      """)
    try fixture.succeed(["pull", "database"])
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["pull", "web"], environment: ["PROVIDER_MODE": "legacy"])
    #expect(try fixture.actions() == ["image pull alpine:web"])
    try fixture.succeed(["pull", "web"])
    let actions = try fixture.actions()
    try #require(actions.count == 4)
    #expect(actions[2].contains("pull --project-name=\(fixture.name)"))
    #expect(actions[2].contains("--image=alpine:web --source=registry --policy=always"))
    #expect(actions.last == "save alpine:web")
    #expect(try fixture.contents("image-stream") == "archive-body")
  }

  @Test func decodesTheProviderJSONStreamAndSkipsContainerReadinessForProviders() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        storage: {provider: {type: fixture}}
        web:
          image: alpine:web
          network_mode: none
          depends_on:
            database: {condition: service_healthy}
            storage: {condition: service_completed_successfully}
      """)
    try fixture.succeed(["up", "-d", "web"], environment: ["PROVIDER_MODE": "json-stream"])
    let actions = try fixture.actions()
    #expect(actions.filter { $0.hasPrefix("provider up") }.count == 2)
    #expect(actions.last == "start \(fixture.name)-web-1")
    #expect(
      try fixture.contents("environment-\(fixture.name)-web-1")
        == "DATABASE_URL=west=1\nHOSTNAME=\(fixture.name)-web-1\nSTORAGE_URL=west=1\nZONE=provider\n"
    )
  }

  @Test func reportsProviderProgressAndVerboseDiagnosticsWithoutExposingOptions() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      #"""
      services:
        database:
          provider:
            type: fixture
            options:
              region: "private-first\nprivate-second"
      """#)
    let environment = ["PROVIDER_MODE": "diagnostics"]
    let plain = try fixture.succeed(["--progress", "plain", "create"], environment: environment)
    #expect(plain.error.contains("database: preparing [redacted]"))
    #expect(!plain.error.contains("debug provider"))
    #expect(!plain.error.contains("private-first"))

    let json = try fixture.succeed(
      ["--verbose", "--progress", "json", "create"], environment: environment)
    let events = try json.error.split(whereSeparator: \.isNewline).map {
      try #require(
        JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String])
    }
    let provider = events.filter { $0["id"] == "Service database" }
    #expect(
      provider.compactMap { $0["text"] } == [
        "Creating", "Provider update", "Provider debug", "Created",
      ])
    #expect(provider.compactMap { $0["details"] } == ["preparing [redacted]", "debug provider"])
    #expect(!json.error.contains("private-first"))
    #expect(!json.error.contains("private-second"))
  }

  @Test func endsTheProviderProcessWhenItsOutputClosesWithTruncatedJSON() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let result = try fixture.invoke(["create"], environment: ["PROVIDER_MODE": "truncated-json"])
    #expect(result.status != 0 && result.error.contains("invalid provider JSON message"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("after-eof").path))
    try fixture.succeed(["down"])
    #expect(
      try fixture.actions() == [
        "provider up --project-name=\(fixture.name) database",
        "provider down --project-name=\(fixture.name) database",
      ])
  }

  @Test func checksBothPullDestinationsAndPreservesProviderRefreshPolicy() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {web: {image: 'alpine:web', provider: {type: fixture}}}")
    try fixture.succeed(["pull", "--policy", "missing", "web"])
    let cached = try fixture.actions()
    #expect(cached.first?.contains("--source=registry --policy=always") == true)
    #expect(!cached.contains("image pull alpine:web"))

    try fixture.clearActions()
    let result = try fixture.invoke(["pull", "web"], environment: ["FIXTURE_HOST_PULL_FAIL": "1"])
    #expect(result.status != 0 && result.error.contains("container image pull failed"))
    let failed = try fixture.actions()
    #expect(failed.first == "image pull alpine:web")
    #expect(failed.contains { $0.contains("--source=registry --policy=always") })
    #expect(failed.last == "save alpine:web")
  }

  @Test func reportsPlatformImageFactsAndCompletesIndependentProviderPulls() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        first: {image: 'alpine:web', platform: linux/arm64, provider: {type: fixture}}
        second: {image: 'alpine:web', platform: linux/arm64, provider: {type: fixture}}
      """)
    let host = ["FIXTURE_VARIANTS": "1", "FIXTURE_PROVIDER_PULL_FAIL": "first"]
    let result = try fixture.invoke(["--parallel", "1", "pull"], environment: host)
    #expect(result.status == 35 && result.error.contains("for service first"))
    let actions = try fixture.actions()
    #expect(actions.contains { $0.hasPrefix("provider pull") && $0.hasSuffix(" second") })
    #expect(
      actions.contains {
        $0.contains("--digest=sha256:arm --created=2026-02-01T00:00:00Z second")
      })
    #expect(actions.last == "save alpine:web")
  }

  @Test func buildsAnAbsentTaggedProviderImageBeforeDistribution() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.put("FROM scratch\n", in: "Dockerfile")
    try fixture.write(
      """
      services:
        web:
          image: alpine:web
          build: .
          provider: {type: fixture}
      """)
    let env = ["FIXTURE_IMAGE_MISSING_UNTIL_BUILD": "1"]
    try fixture.succeed(["up", "-d", "web"], environment: env)
    let built = try fixture.actions()
    #expect(built.first == "build")
    #expect(built.dropFirst().first?.contains("--source=local --policy=missing") == true)
    #expect(built.contains("save alpine:web"))
    let data = Data(try fixture.contents("service-config").utf8)
    let config = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(config["image"] as? String == "alpine:web" && config["build"] == nil)

    try fixture.clearActions()
    try fixture.succeed(["pull", "--ignore-buildable", "web"], environment: env)
    let pulled = try fixture.actions()
    #expect(pulled.first?.contains("--source=registry --policy=always") == true)
    #expect(pulled.last == "save alpine:web")
    #expect(!pulled.contains("image pull alpine:web"))

    try fixture.clearActions()
    try fixture.succeed(["build", "web"], environment: env)
    #expect(try fixture.actions() == ["build"])
  }

  @Test(arguments: ["default", "remote"], ["arm64", "amd64"])
  func distributesBuilderDefaultImagesWithoutReplacingTheConsumerTag(
    builder: String, architecture: String
  ) throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.put("FROM scratch\n", in: "Normal")
    try fixture.put("FROM scratch\n", in: "Provider")
    try fixture.write(
      """
      services:
        maker:
          image: alpine:web
          pull_policy: build
          network_mode: none
          build: {context: ., dockerfile: Normal}
          depends_on: [external]
        external:
          image: alpine:web
          platform: linux/arm64
          pull_policy: missing
          provider: {type: fixture}
          build: {context: ., dockerfile: Provider}
      """)
    var environment = try platformImageEnvironment(fixture, builder: builder, arch: architecture)
    let needsFallback = architecture == "amd64"
    for rejectImage in needsFallback ? [true, false] : [false] {
      try fixture.clearActions()
      environment["FIXTURE_REJECT_IMAGE"] = rejectImage ? "1" : "0"
      let result = try fixture.invoke(
        ["--parallel", "1", "create", "maker"], environment: environment)
      let actions = try fixture.actions()
      #expect(result.status == (rejectImage ? 35 : 0), Comment(rawValue: result.error))
      let normalImage = "Normal linux/\(architecture)"
      let providerImage = needsFallback ? "Provider linux/arm64" : normalImage
      #expect(
        actions.filter { $0.hasPrefix("build ") }
          == (needsFallback
            ? ["build \(normalImage)", "build \(providerImage)"] : ["build \(normalImage)"]))
      #expect(actions.contains("received external local alpine:web \(providerImage)"))
      #expect(
        actions.filter { $0.hasPrefix("launch ") }
          == (rejectImage ? [] : ["launch alpine:web \(normalImage)"]))
      let state = Data(try fixture.contents("images.json").utf8)
      let images = try JSONDecoder().decode([String: String].self, from: state)
      #expect(images == ["alpine:web": normalImage])
      try expectNoImageWorkspaces(actions, in: environment)
    }
  }

  enum SharedImageCase: CaseIterable, Sendable {
    case canonicalAlias, disjointPlatforms, forcedRecipe, cachedConsumer, siblingProviders
    case consumerAdditionalTag, providerAdditionalTag
  }

  @Test(arguments: ["default", "remote"], SharedImageCase.allCases)
  func distributesEachProviderImageWithoutClobberingPublicTags(
    builder: String, scenario: SharedImageCase
  ) throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    for recipe in ["Normal", "Provider", "Provider2"] {
      try fixture.put("FROM scratch\n", in: recipe)
    }
    let shared = "localhost/shared:latest"
    let other = "localhost/maker:latest"
    let cached = "localhost/cached:latest"
    let extra = "localhost/provider-extra:latest"
    let providerTag = scenario == .canonicalAlias ? "localhost/shared" : shared
    let normalTag =
      [.siblingProviders, .consumerAdditionalTag, .providerAdditionalTag].contains(scenario)
      ? other : shared
    let needsCachedConsumer = scenario == .cachedConsumer
    let normalArm = scenario == .canonicalAlias || scenario == .forcedRecipe
    let normalArch = normalArm ? "arm64" : "amd64"
    let normalPlatform =
      [.canonicalAlias, .providerAdditionalTag].contains(scenario)
      ? "" : "    platform: linux/\(normalArch)"
    let normalOutput = "\(needsCachedConsumer ? "Cached" : "Normal") linux/\(normalArch)"
    let providerOutput = scenario == .canonicalAlias ? normalOutput : "Provider linux/arm64"
    let consumerTags =
      [.consumerAdditionalTag, .providerAdditionalTag].contains(scenario)
      ? ", tags: [\(shared)]" : ""
    let providerTags = scenario == .providerAdditionalTag ? ", tags: [\(cached), \(extra)]" : ""
    let normalBuild =
      needsCachedConsumer ? "" : "    build: {context: ., dockerfile: Normal\(consumerTags)}"
    let services =
      switch scenario {
      case .siblingProviders:
        """
          secondary:
            image: \(shared)
            platform: linux/amd64
            pull_policy: missing
            provider: {type: fixture}
            build: {context: ., dockerfile: Provider2}
        """
      case .providerAdditionalTag:
        """
          cache:
            image: \(cached)
            platform: linux/amd64
            pull_policy: never
            network_mode: none
        """
      default: ""
      }
    let dependencies =
      switch scenario {
      case .siblingProviders: "external, secondary"
      case .providerAdditionalTag: "external, cache"
      default: "external"
      }
    try fixture.write(
      """
      services:
        maker:
          image: \(normalTag)
      \(normalPlatform)
          pull_policy: \(needsCachedConsumer ? "never" : "build")
          network_mode: none
          depends_on: [\(dependencies)]
      \(normalBuild)
        external:
          image: \(providerTag)
          platform: linux/arm64
          pull_policy: missing
          provider: {type: fixture}
          build: {context: ., dockerfile: Provider\(providerTags)}
      \(services)
      """)
    let cachedOutput = "Cached linux/amd64"
    if needsCachedConsumer || scenario == .providerAdditionalTag {
      let cachedTag = needsCachedConsumer ? shared : cached
      try fixture.put("{\"\(cachedTag)\":\"\(cachedOutput)\"}", in: "images.json")
    }

    let environment = try platformImageEnvironment(fixture, builder: builder, arch: normalArch)
    let flags = scenario == .forcedRecipe ? ["--build"] : []
    try fixture.succeed(
      ["--parallel", "1", "create"] + flags + ["maker"], environment: environment)
    let actions = try fixture.actions()
    var received = ["received external local \(providerTag) \(providerOutput)"]
    var launches = ["launch \(normalTag) \(normalOutput)"]
    var publicImages = [normalTag: normalOutput]
    switch scenario {
    case .siblingProviders:
      received.append("received secondary local \(shared) Provider2 linux/amd64")
      publicImages[shared] = "Provider linux/arm64"
    case .consumerAdditionalTag:
      publicImages[shared] = normalOutput
    case .providerAdditionalTag:
      launches.append("launch \(cached) \(cachedOutput)")
      publicImages[shared] = normalOutput
      publicImages[cached] = cachedOutput
      publicImages[extra] = providerOutput
    default: break
    }
    #expect(actions.filter { $0.hasPrefix("received ") }.sorted() == received.sorted())
    #expect(actions.filter { $0.hasPrefix("launch ") }.sorted() == launches.sorted())
    let state = Data(try fixture.contents("images.json").utf8)
    let images = try JSONDecoder().decode([String: String].self, from: state)
    #expect(images == publicImages)
    try expectNoImageWorkspaces(actions, in: environment)
  }

  private func platformImageEnvironment(
    _ fixture: ProviderFixture, builder: String, arch: String
  ) throws -> [String: String] {
    let manager = FileManager.default
    try manager.moveItem(
      at: fixture.directory.appendingPathComponent("container"),
      to: fixture.directory.appendingPathComponent("container-default"))
    let tools = fixture.directory.appendingPathComponent("bin")
    let scratch = fixture.directory.appendingPathComponent("scratch")
    for directory in [tools, scratch] {
      try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    for path in ["container", "bin/docker", "docker/cli-plugins/docker-fixture"] {
      try fixture.install(Self.platformImageTool, as: path)
    }
    return [
      "PATH": "\(tools.path):\(fixture.directory.path):/usr/bin:/bin",
      "BUILDX_BUILDER": builder, "FIXTURE_DEFAULT_PLATFORM": "linux/\(arch)",
      "TMPDIR": scratch.path,
    ]
  }

  private func expectNoImageWorkspaces(_ actions: [String], in environment: [String: String]) throws
  {
    let manager = FileManager.default
    let temporary = actions.filter { $0.hasPrefix("temporary ") }
    #expect(!temporary.isEmpty)
    for path in temporary {
      #expect(!manager.fileExists(atPath: String(path.dropFirst("temporary ".count))))
    }
    let scratch = try #require(environment["TMPDIR"])
    #expect(try manager.contentsOfDirectory(atPath: scratch).isEmpty)
  }

  private static let platformImageTool = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use Archive::Tar;
    use Digest::SHA qw(sha256_hex);
    use File::Basename qw(basename dirname);
    use JSON::PP;

    chdir $ENV{FIXTURE_ROOT} or die $!;
    my $tool = basename($0);
    my $default = $ENV{FIXTURE_DEFAULT_PLATFORM};
    my $store = 'images.json';
    $| = 1;

    sub option {
        my ($flag) = @_;
        for my $i (0 .. $#ARGV) { return $ARGV[$i + 1] if $ARGV[$i] eq $flag }
        return undef;
    }
    sub provider_arg {
        my ($name) = @_;
        my $prefix = "--$name=";
        for my $arg (@ARGV) {
            return substr($arg, length($prefix)) if index($arg, $prefix) == 0;
        }
        die "missing $prefix in @ARGV";
    }
    sub image_key {
        my ($ref) = @_;
        return $ref if index($ref, '@') >= 0 || index(basename($ref), ':') >= 0;
        return "$ref:latest";
    }
    sub read_json {
        open my $in, '<', shift or die $!;
        local $/;
        return decode_json(<$in>);
    }
    sub write_json {
        my ($path, $value) = @_;
        open my $out, '>', $path or die $!;
        print $out encode_json($value);
        close $out or die $!;
    }
    sub record {
        open my $log, '>>', 'actions' or die $!;
        print $log join(' ', @_), "\n";
        close $log or die $!;
    }

    if ($tool eq 'docker') {
        die "@ARGV" unless $ARGV[0] eq 'buildx';
        if ($ARGV[1] eq 'version') { print "github.com/docker/buildx v0.39.0\n"; exit }
        die "@ARGV" unless $ARGV[1] eq 'bake';
        my $plan = read_json(option('--file'));
        record('temporary', dirname(option('--file')));
        for my $name (@{$plan->{group}{default}{targets}}) {
            my $target = $plan->{target}{$name};
            my $platform = ($target->{platforms} // [])->[0] // $default;
            my $output = basename($target->{dockerfile}) . " $platform";
            record('build', $output);
            write_json($target->{output}[0]{dest}, {image_key($target->{tags}[0]) => $output});
        }
        exit;
    }
    if ($tool eq 'docker-fixture') {
        die "@ARGV" unless $ARGV[0] eq 'compose';
        if ($ARGV[1] eq 'metadata') { print qq({"pull":{},"up":{}}\n); exit }
        exit if $ARGV[2] eq 'up';
        die "@ARGV" unless $ARGV[2] eq 'pull';
        my $image = provider_arg('image');
        print encode_json({type => 'get-image', message => $image}), "\n";
        my $header = decode_json(scalar <STDIN>);
        die encode_json($header) unless ($header->{encoding} // '') eq 'chunked';
        my $payload = '';
        while (1) {
            my $line = <STDIN>;
            die "invalid image chunk length" unless defined $line && $line =~ /\A[0-9a-fA-F]+\r\n\z/;
            my $size = hex($line);
            last if $size == 0;
            my ($chunk, $end);
            read(STDIN, $chunk, $size) == $size or die "short image chunk";
            read(STDIN, $end, 2) == 2 && $end eq "\r\n" or die "invalid image chunk";
            $payload .= $chunk;
        }
        open my $input, '<', \$payload or die $!;
        my $tar = Archive::Tar->new($input) or die "invalid image archive";
        my %files;
        for my $entry ($tar->get_files) {
            next unless $entry->is_file;
            my $path = $entry->full_path;
            $path =~ s{\A\./}{};
            $files{$path} = $entry;
        }
        my $root = decode_json($files{'index.json'}->get_content)->{manifests}[0];
        my $reference = $root->{annotations}{'org.opencontainers.image.ref.name'};
        die "unexpected image name $reference for $image" unless $reference eq $image;
        die "invalid image digest" unless $root->{digest} =~ /\Asha256:(?<digest>[0-9a-f]{64})\z/;
        my $digest = $+{digest};
        my $contents = $files{"blobs/sha256/$digest"}->get_content;
        die "invalid image blob" unless sha256_hex($contents) eq $digest;
        die "pull metadata describes another image" unless provider_arg('digest') eq $root->{digest};
        record('received', $ARGV[-1], provider_arg('source'), $reference, $contents);
        exit(($ENV{FIXTURE_REJECT_IMAGE} // '0') eq '1' ? 35 : 0);
    }

    my $images = -f $store ? read_json($store) : {};
    my $reference = $ARGV[-1];
    my $key = image_key($reference);
    if ($ARGV[0] eq 'build') {
        my $platform = option('--platform') // $default;
        my $output = basename(option('--file')) . " $platform";
        record('build', $output);
        for my $i (0 .. $#ARGV - 1) {
            $images->{image_key($ARGV[$i + 1])} = $output if $ARGV[$i] eq '--tag';
        }
        write_json($store, $images);
    } elsif ($ARGV[0] eq 'create') {
        my $output = $images->{$key} // die "missing $reference";
        record('launch', $reference, $output);
        $ENV{FIXTURE_CREATED_IMAGE_DIGEST} = 'sha256:' . sha256_hex($output);
        exec './container-default', @ARGV;
    } elsif (join(' ', @ARGV[0, 1]) eq 'image load') {
        write_json($store, {%$images, %{read_json(option('--input'))}});
    } elsif (join(' ', @ARGV[0, 1]) eq 'image tag') {
        $images->{$key} = $images->{image_key($ARGV[-2])} // die "missing $ARGV[-2]";
        write_json($store, $images);
    } elsif (join(' ', @ARGV[0, 1]) eq 'image inspect') {
        my $output = $images->{$key} // die "Error: image not found: $reference\n";
        my ($os, $arch) = split '/', (split ' ', $output)[1];
        print encode_json([{
            configuration => {descriptor => {digest => 'sha256:' . sha256_hex($output)}},
            variants => [{platform => {os => $os, architecture => $arch}}],
        }]), "\n";
    } elsif (join(' ', @ARGV[0, 1]) eq 'image save') {
        my $output = $images->{$key} // die "missing $reference";
        my $platform = option('--platform');
        die "wrong platform for $reference" if defined $platform && $platform ne (split ' ', $output)[1];
        my $digest = sha256_hex($output);
        my $tar = Archive::Tar->new;
        $tar->add_data('oci-layout', '{"imageLayoutVersion":"1.0.0"}');
        $tar->add_data("blobs/sha256/$digest", $output);
        $tar->add_data('index.json', encode_json({schemaVersion => 2, manifests => [{
            mediaType => 'application/vnd.oci.image.index.v1+json',
            digest => "sha256:$digest", size => length($output),
            annotations => {'org.opencontainers.image.ref.name' => $reference},
        }]}));
        my $path = option('--output');
        my $directory = dirname($path);
        record('temporary', basename($directory) eq 'layout' ? dirname($directory) : $directory);
        $tar->write($path) or die "write image archive";
    } elsif (join(' ', @ARGV[0, 1]) eq 'image delete') {
        my @references = grep { !/^--/ } @ARGV[2 .. $#ARGV];
        delete @{$images}{map { image_key($_) } @references};
        write_json($store, $images);
    } else {
        exec './container-default', @ARGV;
    }
    """#

  @Test func discoversTheDockerConfigExtraDirectoryBeforeTheUserPluginDirectory() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    let docker = fixture.directory.appendingPathComponent("docker")
    let extra = fixture.directory.appendingPathComponent("extra")
    try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: false)
    let userProvider = docker.appendingPathComponent("cli-plugins/docker-fixture")
    let extraProvider = extra.appendingPathComponent("docker-fixture")
    try FileManager.default.moveItem(at: userProvider, to: extraProvider)
    try fixture.put(
      """
      #!/bin/sh
      exit 78
      """, in: "docker/cli-plugins/docker-fixture")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: userProvider.path)
    let config = try JSONEncoder().encode(["cliPluginsExtraDirs": [extra.path]])
    try config.write(to: docker.appendingPathComponent("config.json"))
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    try fixture.succeed(
      ["up", "-d"], environment: ["DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND": "docker"])
    #expect(try fixture.actions() == ["provider up --project-name=\(fixture.name) database"])
  }

  @Test(arguments: ["fixture", "Fixture_Tool.v1"])
  func discoversBareProvidersOnAbsoluteHostPATHOutsideTheProject(type: String) throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    let path = fixture.directory.deletingLastPathComponent().appendingPathComponent(
      UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: path) }
    try FileManager.default.moveItem(
      at: fixture.directory.appendingPathComponent("docker/cli-plugins/docker-fixture"),
      to: path.appendingPathComponent(type))
    try fixture.write(
      "services: {database: {provider: {type: \(type), options: {region: [west, east]}}}}")
    let host = ["PATH": "\(path.path):\(fixture.directory.path):/usr/bin:/bin"]
    try fixture.succeed(["up", "-d"], environment: host)
    try fixture.succeed(["down"], environment: host)
    #expect(
      try fixture.actions() == [
        "provider up --project-name=\(fixture.name) --region=west --region=east database",
        "provider down --project-name=\(fixture.name) database",
      ])
  }

  @Test func providerEnvironmentOverridesModelVariablesAndRunOverridesBoth() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database:
          provider: {type: fixture}
          scale: 0
          models: [database-model]
        web:
          image: alpine:web
          network_mode: none
          depends_on: [database]
          models:
            web-model: {model_var: ZONE}
      models:
        database-model: {model: ai/database}
        web-model: {model: ai/web}
      """)
    let host = ["COMPOSE_MODEL_ENDPOINT": "http://models.example.test/v1"]
    try fixture.succeed(["up", "-d", "web"], environment: host)
    let data = Data(try fixture.contents("service-config").utf8)
    let config = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(
      (config["environment"] as? [String: String])?["DATABASE_MODEL_URL"]
        == "http://models.example.test/v1")
    #expect(
      try fixture.contents("environment-\(fixture.name)-web-1").split(separator: "\n")
        .contains("ZONE=provider"))
    try fixture.succeed(["run", "--rm", "-e", "ZONE=manual", "web", "true"], environment: host)
    #expect(try fixture.contents("environment").split(separator: "\n").contains("ZONE=manual"))
  }

  @Test func hostProviderReceivesModelVariablesWithNoGuestNetwork() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database:
          provider: {type: fixture}
          network_mode: none
          models:
            chat-bot: {}
            custom: {model_var: CUSTOM_MODEL, endpoint_var: CUSTOM_ENDPOINT}
      models:
        chat-bot: {model: ai/chat}
        custom: {model: ai/custom}
      """)
    let endpoint = "http://127.0.0.1:12434/v1"
    try fixture.succeed(["up", "-d"], environment: ["COMPOSE_MODEL_ENDPOINT": endpoint])
    let config = Data(try fixture.contents("service-config").utf8)
    let service = try #require(JSONSerialization.jsonObject(with: config) as? [String: Any])
    #expect(
      service["environment"] as? [String: String] == [
        "CHAT_BOT_MODEL": "ai/chat", "CHAT_BOT_URL": endpoint,
        "CUSTOM_MODEL": "ai/custom", "CUSTOM_ENDPOINT": endpoint,
      ])
    #expect(try fixture.actions() == ["provider up --project-name=\(fixture.name) database"])
    try fixture.succeed(["down"])
  }

  @Test func oneOffContainersReceiveProviderVariablesAndRespectRunOverrides() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web: {image: 'alpine:web', network_mode: none, depends_on: [database]}
      """)
    let denied = try fixture.invoke(["run", "--rm", "database", "true"])
    #expect(denied.status != 0 && denied.error.contains("cannot run a one-off container"))
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["run", "--rm", "--name", "one-off", "-e", "ZONE=override", "web", "true"])
    #expect(
      try fixture.actions() == [
        "provider up --project-name=\(fixture.name) database", "run one-off",
      ])
    #expect(
      try fixture.contents("environment")
        == "DATABASE_URL=west=1\nHOSTNAME=one-off\nZONE=override\n")
  }

  @Test func removesTheProvisionalRelayNetworkIfProvisioningFails() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let result = try fixture.invoke(["up", "-d"], environment: ["PROVIDER_MODE": "relay-error"])
    #expect(result.status != 0 && result.error.contains("provision failed after relay info"))
    let actions = try fixture.actions()
    let created = try #require(actions.first { $0.hasPrefix("network create compose-relay-") })
    #expect(actions.last == created.replacingOccurrences(of: "create", with: "delete"))
  }

  @Test func recoversAnAttemptedProviderAfterProvisioningAndTeardownFail() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web: {image: 'alpine:web', network_mode: none, depends_on: [database]}
      """)
    let rollout = try fixture.invoke(
      ["up", "-d", "web"], environment: ["PROVIDER_MODE": "partial"])
    #expect(rollout.status != 0 && rollout.error.contains("failed after creating fixture resource"))
    #expect(try fixture.contents("provider-resource") == "created\n")
    let up = "provider up --project-name=\(fixture.name) database"
    let down = "provider down --project-name=\(fixture.name) database"
    #expect(try fixture.actions() == [up])

    let recovery = ["-p", fixture.name, "down"]
    let failed = try fixture.invoke(recovery, environment: ["PROVIDER_MODE": "partial"])
    #expect(failed.status == 24)
    #expect(try fixture.contents("provider-resource") == "created\n")
    try fixture.succeed(recovery)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("provider-resource").path))
    try fixture.succeed(recovery)
    #expect(try fixture.actions() == [up, down, down])
  }

  @Test func providerProxyValuesReachTheGuestWithoutChangingBackendProcessProxies() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web:
          image: 'alpine:web'
          depends_on: [database]
          environment: {HTTP_PROXY: service-canary}
      """)
    try fixture.succeed(
      ["up", "-d", "web"],
      environment: ["PROVIDER_MODE": "proxy", "HTTP_PROXY": "host-provider"])
    let guest = "\(fixture.name)-web-1"
    let entries = try fixture.contents("environment-\(guest)").split(separator: "\n")
    #expect(entries.contains("HTTP_PROXY=provider-upper-canary"))
    #expect(entries.contains("http_proxy=provider-lower-canary"))
    #expect(!entries.contains("HTTP_PROXY=service-canary"))
    #expect(try fixture.contents("host-proxy-\(guest)") == "host-provider|absent\n")
    #expect(try !fixture.contents("argv-\(guest)").contains("-canary"))
  }

  @Test func relayUsesProjectAndDedicatedNetworksAndCanBeCleanedFromInventory() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web: {image: 'alpine:web', depends_on: [database]}
      """)
    try fixture.put(
      #"{"proxies":{"default":{"httpProxy":"http://proxy.invalid"}}}"#, in: "docker/config.json")
    let env = ["PROVIDER_MODE": "relay-local"]
    try fixture.succeed(["up", "-d", "web"], environment: env)
    let relay = "\(fixture.name)-database-1"
    let consumer = "\(fixture.name)-web-1"
    #expect(
      try fixture.contents("environment-\(relay)")
        == "HOSTNAME=\(relay)\nRELAY_ROUTES=80=192.0.2.1:5300\n")
    let workloadEnvironment = try fixture.contents("environment-\(consumer)")
    #expect(workloadEnvironment.contains("HTTP_PROXY=http://proxy.invalid\n"))
    #expect(workloadEnvironment.contains("http_proxy=http://proxy.invalid\n"))
    let links = try fixture.contents("network-arguments-\(relay)")
    #expect(links.split(separator: "\n").contains("\(fixture.name)_default"))
    let hosts = try fixture.contents("hosts-\(consumer)")
    #expect(hosts.split(separator: "\n").contains("192.0.2.50 \(relay) database"))
    #expect(links.contains("compose-relay-"))
    let policies = try fixture.actions()
    #expect(
      (policies.firstIndex(of: "start \(relay)") ?? .max)
        < (policies.firstIndex(of: "create \(consumer)") ?? .min))
    let protection = try fixture.invoke(["exec", "database", "sh"])
    #expect(protection.status != 0 && protection.error.contains("provider network relay"))
    let copy = try fixture.invoke(["cp", "database:/tmp", "local"])
    #expect(copy.status != 0 && copy.error.contains("provider network relay"))

    try fixture.clearActions()
    try fixture.succeed(["up", "-d", "web"], environment: env)
    #expect(try fixture.actions() == ["provider up --project-name=\(fixture.name) database"])
    try fixture.succeed(["stop", "database"])
    try fixture.succeed(["start", "database"])
    #expect(try fixture.actions().last == "start \(relay)")

    try fixture.clearActions()
    try fixture.write("services: {untrusted: {provider: {type: fixture}}}")
    try fixture.succeed(["-p", fixture.name, "down", "database"])
    let teardown = try fixture.actions()
    #expect(
      teardown.prefix(5) == [
        "stop \(consumer)", "delete \(consumer)", "stop \(relay)", "delete \(relay)",
        "provider down --project-name=\(fixture.name) database",
      ])
    #expect(teardown.contains(where: { $0.hasPrefix("network delete compose-relay-") }))
    try fixture.clearActions()
    try fixture.succeed(["-p", fixture.name, "down"])
    #expect(try fixture.actions().isEmpty)
  }

  @Test(arguments: [nil, "", "registry.example/host-relay:v1"] as [String?])
  func relayImageUsesTheShellThenDotenv(host: String?) throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        database: {provider: {type: fixture}}
        web: {image: 'alpine:web', depends_on: [database]}
      """)
    let dotenv = "registry.example/dotenv-relay:v1"
    try fixture.put("COMPOSE_RELAY_IMAGE=\(dotenv)\n", in: ".env")
    var environment = ["PROVIDER_MODE": "relay-loopback"]
    environment["COMPOSE_RELAY_IMAGE"] = host
    try fixture.succeed(["up", "-d", "web"], environment: environment)
    let expected = host == "" ? "docker/compose-relay:v1" : host ?? dotenv
    #expect(
      try fixture.contents("inspected-images").split(separator: "\n").contains(Substring(expected)))
  }

  @Test func customLoopbackRelayRetainsLegacyRoutingAndDiagnostics() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let env = ["PROVIDER_MODE": "relay-loopback", "COMPOSE_RELAY_IMAGE": "docker/compose-relay:v1"]
    let relay = "\(fixture.name)-database-1"
    let first = try fixture.succeed(["up", "-d"], environment: env)
    #expect(first.error.contains("no registered host.container.internal DNS domain"))
    #expect(
      try fixture.contents("environment-\(relay)")
        == "HOSTNAME=\(relay)\nRELAY_ROUTES=80=host.container.internal:5300\n")
    try fixture.clearActions()
    let configured = try fixture.succeed(
      ["up", "-d"],
      environment: [
        "PROVIDER_MODE": "relay-loopback", "COMPOSE_RELAY_IMAGE": "docker/compose-relay:v1",
        "FIXTURE_DNS_DOMAINS": #"["Host.Container.Internal."]"#,
      ])
    #expect(!configured.error.contains("host.container.internal DNS domain"))
    #expect(try fixture.actions() == ["provider up --project-name=\(fixture.name) database"])
    try fixture.clearActions()
    try fixture.put("5400", in: "relay-port")
    let changed = try fixture.succeed(["up", "-d"], environment: env)
    #expect(changed.error.contains("no registered host.container.internal DNS domain"))
    #expect(
      try fixture.actions().suffix(4) == [
        "stop \(relay)", "delete \(relay)", "create \(relay)", "start \(relay)",
      ])
    #expect(
      try fixture.contents("environment-\(relay)")
        == "HOSTNAME=\(relay)\nRELAY_ROUTES=80=host.container.internal:5400\n")
    try fixture.clearActions()
    try fixture.succeed(["up", "-d"])
    #expect(try fixture.actions().suffix(2) == ["stop \(relay)", "delete \(relay)"])
  }

  @Test(arguments: ["[", "[null]", "lookup-failed"])
  func loopbackRelayDoesNotAssumeDNSStateWhenListingFails(domains: String) throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let result = try fixture.succeed(
      ["up", "-d"],
      environment: [
        "PROVIDER_MODE": "relay-loopback", "COMPOSE_RELAY_IMAGE": "docker/compose-relay:v1",
        "FIXTURE_DNS_DOMAINS": domains,
      ])
    #expect(!result.error.contains("host.container.internal DNS domain"))
    #expect(try fixture.actions().last == "start \(fixture.name)-database-1")
  }

  @Test func privateRelayReusesTheWorkerAndReplacesChangedEndpoints() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down", "-t", "0"]) }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let env = ["PROVIDER_MODE": "relay-mixed"]
    let relay = "\(fixture.name)-database-1"
    let first = try fixture.succeed(["up", "-d"], environment: env)
    #expect(first.output.isEmpty)
    #expect(!first.error.contains("host.container.internal"))
    let mounts = try fixture.contents("relay-mounts")
    #expect(mounts.contains(":/run/compose-relay-28:ro"))
    #expect(!mounts.contains(":/run/compose-relay-29:ro"))
    #expect(try fixture.contents("relay-config").contains("proxy_pass 192.0.2.3:5500;"))
    try fixture.clearActions()
    try fixture.succeed(["up", "-d"], environment: env)
    #expect(try fixture.actions() == ["provider up --project-name=\(fixture.name) database"])
    try fixture.put("5400", in: "relay-port")
    try fixture.clearActions()
    try fixture.succeed(["up", "-d"], environment: env)
    #expect(
      try fixture.actions().suffix(4) == [
        "stop \(relay)", "delete \(relay)", "create \(relay)", "start \(relay)",
      ])
    #expect(try fixture.contents("relay-mounts") != mounts)
    try fixture.succeed(["stop", "database", "-t", "0"])
    try fixture.clearActions()
    let started = try fixture.succeed(["start", "database"])
    #expect(started.output.isEmpty)
    #expect(try fixture.actions().last == "start \(relay)")
  }

  @Test func privateRelayCleansUpAfterCreateAndStartFailuresAndCanRetry() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    defer { _ = try? fixture.invoke(["down", "-t", "0"]) }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let env = ["PROVIDER_MODE": "relay-loopback"]
    let relay = "\(fixture.name)-database-1"
    for stage in ["create", "start"] {
      let marker = "\(stage)-fails"
      try fixture.put("1", in: marker)
      let failed = try fixture.invoke(["up", "-d"], environment: env)
      #expect(failed.status != 0 && failed.output.isEmpty)
      try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(marker))
      let path = try #require(
        fixture.contents("relay-mounts").split(separator: "\n").first {
          $0.hasSuffix(":/run/compose-relay-28:ro")
        }?.split(separator: ":").first)
      let socket = URL(fileURLWithPath: String(path))
      #expect(!FileManager.default.fileExists(atPath: socket.deletingLastPathComponent().path))
      #expect(
        !FileManager.default.fileExists(
          atPath: fixture.directory.appendingPathComponent("records/\(relay).json").path))
    }
    try fixture.succeed(["up", "-d"], environment: env)
  }

  @Test func wildcardRelayWithPrivateGatewayDoesNotRequireTheHostAlias() throws {
    guard #available(macOS 26, *) else { return }
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    let result = try fixture.succeed(
      ["up", "-d"], environment: ["PROVIDER_MODE": "relay-wildcard"])
    #expect(!result.error.contains("host.container.internal DNS domain"))
    #expect(
      try fixture.contents("environment-\(fixture.name)-database-1")
        == "HOSTNAME=\(fixture.name)-database-1\nRELAY_ROUTES=80=192.0.2.1:5300\n")
  }

  @Test func inventoryTeardownRequiresOriginalConfigurationWhenOptionsWereUsed() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write(
      "services: {database: {provider: {type: fixture, options: {region: private-value}}}}")
    try fixture.succeed(["up", "-d"])
    let directory = fixture.directory
      .appendingPathComponent("Library/Application Support/container-compose/providers")
    let receipts = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    let file = try #require(receipts.first)
    let receipt = try String(contentsOf: file, encoding: .utf8)
    #expect(!receipt.contains("private-value") && !receipt.contains("region"))
    try fixture.clearActions()
    let preview = try fixture.succeed(["--dry-run", "down"])
    #expect(preview.error.contains("[dry-run] provider fixture down database"))
    let denied = try fixture.invoke(["-p", fixture.name, "down"])
    #expect(denied.status != 0 && denied.error.contains("original Compose definition"))
    #expect(try fixture.actions().isEmpty)
    try fixture.put(
      "name: \(fixture.name)\nservices: {database: {provider: {type: fixture}}}", in: "forged.yaml")
    let wrong = try fixture.invoke(["-f", "forged.yaml", "down"])
    #expect(wrong.status != 0 && wrong.error.contains("belongs to a different project definition"))
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["-f", "compose.yaml", "down"])
    #expect(try fixture.actions() == ["provider down --project-name=\(fixture.name) database"])
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test func projectDownReportsMissingConfiguredProvidersAndPreservesInactiveProfiles() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    let original = """
      services:
        database: {profiles: [data], provider: {type: fixture}}
        web: {image: alpine:web, network_mode: none}
      """
    try fixture.write(original)
    try fixture.succeed(["--profile", "data", "up", "-d", "database"])
    try fixture.clearActions()
    try fixture.succeed(["down", "--remove-orphans"])
    #expect(try fixture.actions().isEmpty)

    try fixture.write("services: {web: {image: 'alpine:web', network_mode: none}}")
    try fixture.succeed(["down", "web"])
    for arguments in [["down"], ["down", "--remove-orphans"], ["--dry-run", "down"]] {
      let result = try fixture.invoke(arguments)
      #expect(
        result.status == 1 && result.error.contains("original Compose definition for database"))
      #expect(try fixture.actions().isEmpty)
    }
    try fixture.write(original)
    try fixture.succeed(["--profile", "data", "down"])
    #expect(try fixture.actions() == ["provider down --project-name=\(fixture.name) database"])
  }

  @Test func downRemovesAnOrphanProviderOnlyWhenRequested() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    try fixture.succeed(["up", "-d"])
    try fixture.clearActions()
    try fixture.write("services: {web: {image: 'alpine:web', network_mode: none}}")
    let skipped = try fixture.succeed(["down"])
    #expect(skipped.error.contains("orphan provider database"))
    let preview = try fixture.succeed(["--dry-run", "down", "--remove-orphans"])
    #expect(preview.error.contains("[dry-run] provider fixture down database"))
    #expect(try fixture.actions().isEmpty)
    try fixture.succeed(["down", "--remove-orphans"])
    try fixture.succeed(["down", "--remove-orphans"])
    #expect(try fixture.actions() == ["provider down --project-name=\(fixture.name) database"])
  }

  @Test func providerScaleIsDeliveredAsServiceConfig() throws {
    let fixture = try ProviderFixture()
    defer { fixture.remove() }
    try fixture.write("services: {database: {provider: {type: fixture}}}")
    try fixture.succeed(["scale", "database=4"])
    #expect(try fixture.actions() == ["provider up --project-name=\(fixture.name) database"])
    #expect(try fixture.contents("service-config").contains("\"scale\":4"))
  }
}

private struct ProviderFixture {
  let directory: URL
  let name: String

  init() throws {
    let id = UUID().uuidString.lowercased()
    name = "providers-" + String(id.prefix(8))
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
    let manager = FileManager.default
    try manager.createDirectory(
      at: directory.appendingPathComponent("docker/cli-plugins"), withIntermediateDirectories: true)
    for folder in ["records", "networks"] {
      try manager.createDirectory(
        at: directory.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    for (path, script) in [
      ("docker/cli-plugins/docker-fixture", Self.provider), ("container", Self.container),
    ] {
      try install(script, as: path)
    }
    try clearActions()
  }

  func remove() {
    signalAttachedWorkers()
    try? FileManager.default.removeItem(at: directory)
  }

  func signalAttachedWorkers() {
    let manager = FileManager.default
    let entries =
      (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    for fifo in entries where fifo.pathExtension == "fifo" {
      closeFixturePipe(fifo)
    }
  }

  func put(_ contents: String, in file: String) throws {
    try contents.write(
      to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
  }

  func install(_ script: String, as path: String) throws {
    try put(script, in: path)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent(path).path)
  }

  func write(_ services: String) throws {
    try put("name: \(name)\n" + services, in: "compose.yaml")
  }

  func contents(_ file: String) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
  }

  func actions() throws -> [String] {
    try contents("actions").split(whereSeparator: \.isNewline).map(String.init)
  }

  func clearActions() throws { try put("", in: "actions") }

  @discardableResult
  func succeed(_ arguments: [String], environment: [String: String] = [:]) throws
    -> (status: Int32, output: String, error: String)
  {
    let result = try invoke(arguments, environment: environment)
    try #require(result.status == 0, Comment(rawValue: result.error))
    return result
  }

  func command(_ arguments: [String], environment: [String: String] = [:]) throws -> Process {
    let child = Process()
    child.executableURL = try composeExecutable()
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "PATH": "\(directory.path):/usr/bin:/bin", "HOME": directory.path,
      "CFFIXED_USER_HOME": directory.path, "FIXTURE_ROOT": directory.path,
      "DOCKER_HOST": "unix://\(directory.path)/missing.sock",
      "DOCKER_CONFIG": directory.appendingPathComponent("docker").path, "TMPDIR": directory.path,
    ].merging(environment) { _, value in value }
    child.standardInput = FileHandle.nullDevice
    return child
  }

  func invoke(_ arguments: [String], environment: [String: String] = [:]) throws
    -> (status: Int32, output: String, error: String)
  {
    let child = try command(arguments, environment: environment)
    let output = Pipe()
    let error = Pipe()
    child.standardOutput = output
    child.standardError = error
    try child.run()
    let stdout = output.fileHandleForReading.readDataToEndOfFile()
    let stderr = error.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (
      child.terminationStatus, String(decoding: stdout, as: UTF8.self),
      String(decoding: stderr, as: UTF8.self)
    )
  }

  private static let provider = #"""
    #!/bin/sh
    set -eu
    [ "$1" = compose ] || exit 91
    [ -z "${DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND:-}" ] || exit 89
    cd "$FIXTURE_ROOT"
    if [ "$2" = metadata ]; then
      case "${PROVIDER_MODE:-}" in
        legacy) exit 1 ;;
        stop-only-metadata)
          printf '%s\n' '{"stop":{"parameters":[{"name":"not-declared","required":true}]}}'
          exit 0
          ;;
        required)
          printf '%s\n' '{"up":{"parameters":[{"name":"region","required":true}]}}'
          exit 0
          ;;
      esac
      printf '%s\n' '{"up":{"parameters":[{"name":"region"}]},"stop":{},"pull":{}}'
      exit 0
    fi
    project=$2
    action=$3
    shift 3
    printf 'provider %s %s %s\n' "$action" "$project" "$*" >>actions
    case "$action" in
      up)
        case "${PROVIDER_MODE:-}" in
          diagnostics)
            printf '%s\n' '{"type":"info","message":"preparing private-first\nprivate-second"}'
            printf '%s\n' '{"type":"debug","message":"debug provider"}'
            ;;
          bad-json) printf 'not-json\n'; exit 0 ;;
          truncated-json)
            printf '%s' '{"type":"debug"'
            exec 1>&-
            IFS= read -r unused || printf 'continued after EOF\n' >after-eof
            exit 0
            ;;
          bad-environment) printf '%s\n' '{"type":"setenv","message":"no-assignment"}'; exit 0 ;;
          unknown-message) printf '%s\n' '{"type":"other-message"}'; exit 0 ;;
          bad-endpoint) printf '%s\n' '{"type":"publish-endpoint","message":"80=bad,host:8080"}'; exit 0 ;;
          error) printf '%s\n' '{"type":"error","message":"resource rejected"}'; exit 0 ;;
          nonzero) exit 23 ;;
          partial)
            printf 'created\n' >provider-resource
            printf '%s\n' '{"type":"error","message":"failed after creating fixture resource"}'
            exit 0
            ;;
        esac
        case "$COMPOSE_PROVIDER_MESSAGES" in *get-service-config*) ;; *) exit 92 ;; esac
        if [ "${PROVIDER_MODE:-}" = json-stream ]; then
          printf '\n {\n "type": "get-service-config"\n }{"type":"debug"} \n'
        else
          printf '%s\n' '{"type":"get-service-config"}'
        fi
        IFS= read -r config
        printf '%s\n' "$config" >service-config
        endpoint=west=1
        if [ -f endpoint ]; then endpoint=$(cat endpoint); fi
        printf '{"type":"setenv","message":"URL=%s"}\n' "$endpoint"
        if [ "${PROVIDER_MODE:-}" = collision ]; then
          for service do :; done
          printf '{"type":"rawsetenv","message":"ZONE=%s"}\n' "$service"
          if [ "$service" = alpha ]; then
            printf '%s\n' '{"type":"rawsetenv","message":"ZETA_URL=alpha-override"}'
          fi
        else
          printf '%s\n' '{"type":"rawsetenv","message":"ZONE=provider"}'
        fi
        if [ "${PROVIDER_MODE:-}" = proxy ]; then
          printf '%s\n' '{"type":"rawsetenv","message":"HTTP_PROXY=provider-upper-canary"}'
          printf '%s\n' '{"type":"rawsetenv","message":"http_proxy=provider-lower-canary"}'
        fi
        case "${PROVIDER_MODE:-}" in
          relay-local|relay-error|relay-wildcard)
            printf '%s\n' '{"type":"get-relay-info"}'
            IFS= read -r relay
            printf '%s\n' "$relay" >relay-info
            if [ "$PROVIDER_MODE" = relay-error ]; then
              printf '%s\n' '{"type":"error","message":"provision failed after relay info"}'
              exit 0
            fi
            case "$relay" in *'"gateway":"192.0.2.1"'*) ;; *) exit 97 ;; esac
            case "$PROVIDER_MODE" in
              relay-wildcard) upstream=0.0.0.0 ;;
              *) upstream=192.0.2.1 ;;
            esac
            ;;
          relay-loopback|relay-mixed) upstream=localhost ;;
          *) exit 0 ;;
        esac
        port=5300
        if [ -f relay-port ]; then port=$(cat relay-port); fi
        printf '{"type":"publish-endpoint","message":"80=%s:%s"}\n' "$upstream" "$port"
        if [ "${PROVIDER_MODE:-}" = relay-mixed ]; then
          printf '%s\n' '{"type":"publish-endpoint","message":"81=192.0.2.3:5500"}'
        fi
        ;;
      pull)
        for service do :; done
        if [ "${FIXTURE_PROVIDER_PULL_FAIL:-}" = "$service" ]; then exit 35; fi
        printf '%s\n' '{"type":"get-image","message":"alpine:web"}'
        IFS= read -r header
        case "$header" in *'"encoding":"chunked"'*) ;; *) exit 93 ;; esac
        IFS= read -r size
        IFS= read -r bytes
        IFS= read -r end
        [ "$(printf '%s' "$size" | tr -d '\r')" = c ] || exit 94
        [ "$(printf '%s' "$end" | tr -d '\r')" = 0 ] || exit 95
        printf '%s' "$bytes" | tr -d '\r' >image-stream
        ;;
      stop) ;;
      down)
        if [ "${PROVIDER_MODE:-}" = partial ]; then exit 24; fi
        rm -f provider-resource
        ;;
      *) exit 96 ;;
    esac
    """#

  private static let container = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    \#(fixturePipeWriter)
    operation=$1
    shift
    case "$operation" in
      list)
        printf '['
        separator=
        for record in records/*.json; do
          [ -f "$record" ] || continue
          printf '%s' "$separator"
          cat "$record"
          separator=,
        done
        printf ']\n'
        ;;
      volume) printf '[]\n' ;;
      system)
        [ "$*" = 'dns list --format json' ] || exit 97
        domains=${FIXTURE_DNS_DOMAINS:-[]}
        [ "$domains" != lookup-failed ] || exit 97
        printf '%s\n' "$domains"
        ;;
      network)
        mode=$1
        shift
        case "$mode" in
          list)
            printf '['
            separator=
            for record in networks/*.json; do
              [ -f "$record" ] || continue
              printf '%s' "$separator"
              cat "$record"
              separator=,
            done
            printf ']\n'
            ;;
          create)
            id= labels= separator= network_mode=nat
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --internal) network_mode=hostOnly; shift ;;
                --label)
                  labels="$labels$separator\"${2%%=*}\":\"${2#*=}\""
                  separator=,
                  shift 2
                  ;;
                *) id=$1; shift ;;
              esac
            done
            printf 'network create %s\n' "$id" >>actions
            printf '{"id":"%s","configuration":{"mode":"%s","labels":{%s}},"status":{"ipv4Gateway":"192.0.2.1"}}\n' \
              "$id" "$network_mode" "$labels" >"networks/$id.json"
            ;;
          delete)
            for id do :; done
            printf 'network delete %s\n' "$id" >>actions
            rm "networks/$id.json"
            ;;
          *) exit 98 ;;
        esac
        ;;
      image)
        case "$1" in
          inspect)
            if [ "${FIXTURE_IMAGE_MISSING_UNTIL_BUILD:-}" = 1 ] && [ ! -f built ]; then
              printf 'Error: image not found: %s\n' "$2" >&2
              exit 1
            fi
            printf '%s\n' "$2" >>inspected-images
            if [ "$2" = nginx:alpine ]; then
              printf '%s\n' '[{"configuration":{"descriptor":{"digest":"sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8"}},"variants":[]}]'
            elif [ "${FIXTURE_VARIANTS:-}" = 1 ]; then
              printf '%s\n' '[{"configuration":{"descriptor":{"digest":"sha256:abc"},"creationDate":"2026-01-01T00:00:00Z"},"variants":[{"platform":{"os":"linux","architecture":"amd64"},"digest":"sha256:amd","config":{"created":"2026-01-01T00:00:00Z"}},{"platform":{"os":"linux","architecture":"arm64"},"digest":"sha256:arm","config":{"created":"2026-02-01T00:00:00Z"}}]}]'
            else
              printf '%s\n' '[{"configuration":{"descriptor":{"digest":"sha256:abc"}},"variants":[]}]'
            fi
            ;;
          pull)
            for image do :; done
            printf 'image pull %s\n' "$image" >>actions
            if [ "${FIXTURE_HOST_PULL_FAIL:-}" = 1 ]; then exit 32; fi
            ;;
          save)
            [ "$2" = --output ] || exit 90
            printf archive-body >"$3"
            for image do :; done
            printf 'save %s\n' "$image" >>actions
            ;;
          *) exit 91 ;;
        esac
        ;;
      build)
        printf 'build\n' >>actions
        touch built
        ;;
      create|run)
        printf '%s\n' "$@" >argv-current
        id= labels= separator= networks= net_separator= hosts= relay_image=${FIXTURE_CREATED_IMAGE_DIGEST:-sha256:abc}
        : >relay-mounts-current
        : >environment
        : >network-arguments
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --name) id=$2; shift 2 ;;
            --label) labels="$labels$separator\"${2%%=*}\":\"${2#*=}\""; separator=,; shift 2 ;;
            --env)
              case "$2" in
                *=*) printf '%s\n' "$2" >>environment ;;
                *) if value=$(printenv "$2"); then printf '%s=%s\n' "$2" "$value" >>environment; fi ;;
              esac
              shift 2
              ;;
            --env-file) cat "$2" >>environment; shift 2 ;;
            --volume)
              case "$2" in
                *:/etc/hosts:ro) hosts=${2%:/etc/hosts:ro} ;;
                *:/etc/nginx/compose-relay.conf:ro) cp "${2%:/etc/nginx/compose-relay.conf:ro}" relay-config ;;
                *:/run/compose-relay-*:ro) printf '%s\n' "$2" >>relay-mounts-current ;;
              esac
              shift 2
              ;;
            --network)
              printf '%s\n' "$2" >>network-arguments
              network="${2%%,*}"
              networks="$networks$net_separator{\"network\":\"$network\",\"ipv4Address\":\"192.0.2.50/24\"}"
              net_separator=,
              shift 2
              ;;
            nginx:alpine)
              relay_image=sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8
              shift
              ;;
            *) shift ;;
          esac
        done
        [ -n "$id" ] || exit 92
        printf '%s %s\n' "$operation" "$id" >>actions
        if [ "$operation" = run ]; then exit 0; fi
        if [ -s relay-mounts-current ]; then cp relay-mounts-current relay-mounts; fi
        [ ! -f create-fails ] || exit 33
        if [ -n "$hosts" ]; then cp "$hosts" "hosts-$id"; fi
        cp environment "environment-$id"
        cp argv-current "argv-$id"
        printf '%s|%s\n' "${HTTP_PROXY-absent}" "${http_proxy-absent}" >"host-proxy-$id"
        cp network-arguments "network-arguments-$id"
        printf '{"id":"%s","configuration":{"creationDate":"2026-01-01T00:00:00Z","labels":{%s},"networks":[%s], "image":{"descriptor":{"digest":"%s"}}},"status":{"state":"stopped","networks":[%s]}}\n' \
          "$id" "$labels" "$networks" "$relay_image" "$networks" >"records/$id.json"
        ;;
      start|stop|delete)
        for id do :; done
        printf '%s %s\n' "$operation" "$id" >>actions
        case "$operation" in
          start)
            [ ! -f start-fails ] || exit 34
            if [ "$1" = --attach ]; then
              mkfifo "$id.fifo"
              exec 3<>"$id.fifo"
            fi
            sed -i '' 's/"stopped"/"running","startedDate":"2026-01-01T01:00:01Z"/' "records/$id.json"
            if [ "$1" = --attach ]; then
              if [ -f listen.pl ]; then
                /usr/bin/perl listen.pl "$PPID" "$id.fifo"
                if [ -f "records/$id.json" ]; then
                  sed -i '' 's/"running","startedDate":"2026-01-01T01:00:01Z"/"stopped","startedDate":"2026-01-01T01:00:01Z"/' "records/$id.json"
                fi
              else
                while [ -p "$id.fifo" ]; do
                  if read -r -t 1 stopped <&3; then break; fi
                done
              fi
              rm -f "$id.fifo"
            fi
            ;;
          stop)
            sed -i '' 's/"running","startedDate":"2026-01-01T01:00:01Z"/"stopped"/' "records/$id.json"
            if [ -p "$id.fifo" ]; then write_fixture_pipe "$id.fifo" stopped; fi
            ;;
          delete) rm "records/$id.json" ;;
        esac
        ;;
      *) exit 93 ;;
    esac
    """#
}
