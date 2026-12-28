import Darwin
import Foundation
import Testing

struct GitProjectCLITests {
  @Test func gitIncludesCanDisableTheDirectoryEnvironment() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let source = ["-f", fixture.remote + "#main:no-defaults.yaml"]
    let config = try fixture.config(source)
    #expect(service("worker", in: config)["image"] as? String == "scratch")
    let publication = try fixture.compose(
      source + ["publish", "--dry-run", "--with-env", "--yes", "127.0.0.1:1/unused"])
    #expect(
      publication.code == 0 && publication.output.contains("2 source layers"),
      Comment(rawValue: publication.output))
  }

  @Test func loadsRefFilesAndNestedProjects() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let base = fixture.remote
    let remote = try fixture.config(["-f", base])
    #expect(remote["name"] as? String == fixture.directory.lastPathComponent.lowercased())
    #expect(service("base", in: remote)["image"] as? String == "alpine:3.23")
    #expect(service("override", in: remote).isEmpty)
    let normalized = try fixture.config(["-f", base + "#main:modules/../compose.yaml"])
    #expect(service("base", in: normalized)["image"] as? String == "alpine:3.23")
    for reference in [
      base + "#main:modules",
      base + "#release:modules/compose.yml",
      base + "#refs/changes/14/head:modules",
      base + "?branch=main&subdir=modules%2Fcompose.yml",
      base + "?tag=refs/tags/release&subdir=modules",
      base + "#" + fixture.commit + ":modules/compose.yml",
    ] {
      let result = try fixture.config(["-f", reference])
      let child = service("child", in: result)
      #expect(child["image"] as? String == "busybox:1")
      #expect((child["environment"] as? [String: String])?["LOCAL"] == "yes")
      #expect((child["build"] as? [String: String])?["context"]?.hasSuffix("/modules") == true)
      #expect(service("nested", in: result)["image"] as? String == "alpine:3")
    }
    try fixture.write("ROOT=override\n", to: "root.env")
    let overriding = try fixture.config([
      "--project-directory", fixture.directory.path, "-f", base + "#main:modules/role.yml",
    ])
    let role = service("role", in: overriding)
    #expect((role["environment"] as? [String: String])?["ROOT"] == "override")
    #expect((role["build"] as? [String: String])?["context"] == fixture.directory.path)
    let configured = try fixture.config([], environment: ["COMPOSE_FILE": base])
    #expect(service("base", in: configured)["image"] as? String == "alpine:3.23")

    try fixture.write(
      """
      include: ["\(base)#main:modules"]
      services:
        app:
          extends: {service: role, file: "\(base)#main:modules/role.yml"}
      """, to: "local.yml")
    let combined = try fixture.config(["-f", "local.yml"])
    #expect(service("child", in: combined)["image"] as? String == "busybox:1")
    let app = service("app", in: combined)
    #expect(app["image"] as? String == "alpine:3.23")
    #expect((app["environment"] as? [String: String])?["ROOT"] == "yes")
    #expect(
      (app["build"] as? [String: String])?["context"]?.hasSuffix("/" + fixture.commit) == true)
    #expect(try fixture.cacheEntries() == [fixture.commit])
    let checkout = fixture.cache.appendingPathComponent("container-compose/git/" + fixture.commit)
    #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent(".git").path))
    #expect(
      !FileManager.default.fileExists(atPath: checkout.appendingPathComponent("untracked").path))
  }

  @Test func checksCommitSelectorsBeforeReusingCheckouts() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let base = fixture.remote
    let prefix = fixture.commit.prefix(12).uppercased()
    let incorrect = fixture.commit.first == "0" ? "ffffffffffff" : "000000000000"
    let cold = try fixture.compose([
      "-f", base + "?branch=main&checksum=" + incorrect, "config", "-q",
    ])
    #expect(cold.code == 1 && cold.output.contains("Git Compose checksum mismatch"))
    #expect(try fixture.cacheEntries().isEmpty)

    for query in ["tag=release&checksum=\(prefix)", "branch=main&commit=\(fixture.commit)"] {
      let result = try fixture.config(["-f", base + "?" + query])
      #expect(service("base", in: result)["image"] as? String == "alpine:3.23")
    }
    #expect(try fixture.cacheEntries() == [fixture.commit])
    for selector in [
      "?branch=main&checksum=\(incorrect)",
      "?ref=\(fixture.commit)&commit=\(incorrect)",
      "?tag=release&checksum=\(fixture.tag)",
    ] {
      let result = try fixture.compose(["-f", base + selector, "config", "-q"])
      #expect(result.code == 1 && result.output.contains("Git Compose checksum mismatch"))
    }
    for selector in ["?checksum=private-value", "?checksum=\(prefix)&commit=\(prefix)"] {
      let result = try fixture.compose(["-f", base + selector, "config", "-q"])
      #expect(result.code == 1 && result.output.contains("invalid Git Compose reference"))
      #expect(!result.output.contains("private-value"))
    }

    let result = try fixture.compose([
      "-f", base, "-f", base + "?checksum=" + incorrect, "config", "-q",
    ])
    #expect(result.code == 1 && result.output.contains("Git Compose checksum mismatch"))
  }

  @Test func publishesNestedGitSourcesInTheirLoadedScope() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let base = fixture.remote
    try fixture.write(
      """
      include: ["\(base)#main:modules/publish.yml"]
      services:
        app:
          extends: {file: "\(base)#main:modules/publish-role.yml", service: role}
      """, to: "publish.yml")
    let environment = ["PUBLISH_GIT_REMOTE": base]
    let project = try fixture.config(["-f", "publish.yml"], environment: environment)
    #expect(service("app", in: project)["image"] as? String == "busybox:1")
    #expect(service("helper", in: project)["image"] as? String == "alpine:3")
    #expect(
      (service("helper", in: project)["environment"] as? [String: String])?["VALUE"] == "nested")
    let app = service("app", in: project)
    #expect((app["environment"] as? [String: String])?["ROOT"] == "yes")
    let hook = (app["pre_start"] as? [[String: Any]])?.first
    #expect((hook?["environment"] as? [String: String])?["HOOK"] == "checkout")

    let command = ["-f", "publish.yml", "publish", "--dry-run", "--yes", "127.0.0.1:1/unused"]
    let minimal = try fixture.compose(command, environment: environment)
    #expect(
      minimal.code == 0 && minimal.output.contains("5 source layers"),
      Comment(rawValue: minimal.output))
    let full = try fixture.compose(command + ["--with-env"], environment: environment)
    #expect(
      full.code == 0 && full.output.contains("9 source layers"), Comment(rawValue: full.output))
    #expect(!full.output.contains("private-fixture-value"))

    let wrapper = fixture.directory.appendingPathComponent("git")
    let log = fixture.directory.appendingPathComponent("resolutions")
    try fixture.write(
      """
      #!/bin/sh
      for argument do
        if [ "$argument" = ls-remote ]; then
          /usr/bin/git "$@" || exit $?
          printf 'resolved\\n' >> "$PUBLISH_GIT_RESOLUTIONS"
          /usr/bin/git -C "$PUBLISH_GIT_FIXTURE" update-ref refs/heads/main refs/heads/unsafe
          exit $?
        fi
      done
      exec /usr/bin/git "$@"
      """, to: "git")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    let moved = try fixture.compose(
      command,
      environment: environment.merging([
        "PATH": fixture.directory.path + ":/usr/bin:/bin",
        "XDG_CACHE_HOME": fixture.directory.appendingPathComponent("moving-cache").path,
        "PUBLISH_GIT_RESOLUTIONS": log.path,
        "PUBLISH_GIT_FIXTURE": fixture.directory.appendingPathComponent("fixture.git").path,
      ]) { _, new in new })
    #expect(
      moved.code == 0 && moved.output.contains("5 source layers"), Comment(rawValue: moved.output))
    #expect(try String(contentsOf: log, encoding: .utf8) == "resolved\n")
  }

  @Test func publicationSkipsIncludesFromGitExtendsFiles() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    try fixture.write(
      """
      services:
        app:
          extends: {file: "\(fixture.remote)#main:modules/extends-only.yml", service: template}
      """, to: "publish.yml")
    let project = try fixture.config(["-f", "publish.yml"])
    #expect(service("app", in: project)["image"] as? String == "alpine:3.23")
    let publication = try fixture.compose([
      "-f", "publish.yml", "publish", "--dry-run", "--yes", "127.0.0.1:1/unused",
    ])
    #expect(
      publication.code == 0 && publication.output.contains("2 source layers"),
      Comment(rawValue: publication.output))
  }

  @Test func remoteIncludeOverridesCannotImplicitlyReadLocalProjectFiles() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let local = fixture.directory.appendingPathComponent("local", isDirectory: true)
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
    try fixture.write("services: {local: {image: alpine}}", to: "local/compose.yaml")
    try fixture.write("ROOT=host-only-value\n", to: "local/root.env")
    try fixture.write(
      """
      include:
        - path: [local/compose.yaml, "\(fixture.remote)#main:modules/role.yml"]
      """, to: "include.yml")
    let result = try fixture.compose(["-f", "include.yml", "config", "--format", "json"])
    #expect(result.code == 1 && result.output.contains("include.project_directory"))
    #expect(!result.output.contains("host-only-value"))
    let publication = try fixture.compose([
      "-f", "include.yml", "publish", "--dry-run", "--yes", "--with-env", "127.0.0.1:1/unused",
    ])
    #expect(publication.code == 1 && publication.output.contains("include.project_directory"))
    #expect(!publication.output.contains("host-only-value"))

    try fixture.write(
      """
      include:
        - path: [local/compose.yaml, "\(fixture.remote)#main:modules/role.yml"]
          project_directory: local
      """, to: "include.yml")
    let configured = try fixture.config(["-f", "include.yml"])
    let role = service("role", in: configured)
    #expect((role["environment"] as? [String: String])?["ROOT"] == "host-only-value")
  }

  @Test func publicationRejectsGitPathsOutsideTheirCheckout() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let base = fixture.remote
    let command = ["publish", "--dry-run", "--yes", "--with-env", "127.0.0.1:1/unused"]
    try fixture.write("ROOT=host-only-value\n", to: "root.env")
    try fixture.write("LOCAL=host-only-value\n", to: ".env")
    let root = try fixture.compose(
      [
        "--project-directory", fixture.directory.path, "-f",
        base + "#main:modules/publish-role.yml",
      ]
        + command)
    #expect(root.code == 1 && root.output.contains("services.role.env_file"))

    try fixture.write(
      """
      include:
        - path: "\(base)#main:modules/nested.yml"
          project_directory: .
      """, to: "publish.yml")
    let include = try fixture.compose(["-f", "publish.yml"] + command)
    #expect(include.code == 1 && include.output.contains("include.env_file"))
    #expect(!root.output.contains("host-only-value") && !include.output.contains("host-only-value"))

    let credentials = base.replacingOccurrences(
      of: "git://", with: "git://hidden-user:hidden-password@")
    try fixture.write("include: [\"\(credentials)\"]", to: "publish.yml")
    let rejected = try fixture.compose(["-f", "publish.yml"] + command)
    #expect(rejected.code == 1 && rejected.output.contains("invalid Git Compose reference"))
    #expect(
      !rejected.output.contains("hidden-user") && !rejected.output.contains("hidden-password"))

    _ = try fixture.config(["-f", base])
    try fixture.write("services: {host: {image: host-only-value}}", to: "host.yaml")
    let candidate = fixture.cache.appendingPathComponent(
      "container-compose/git/\(fixture.commit)/modules/compose.yaml")
    try FileManager.default.createSymbolicLink(
      at: candidate, withDestinationURL: fixture.directory.appendingPathComponent("host.yaml"))
    let cached = try fixture.compose(["-f", base + "#main:modules"] + command)
    #expect(cached.code == 1 && cached.output.contains("Compose Git path escapes"))
    #expect(!cached.output.contains("host.yaml") && !cached.output.contains("host-only-value"))
  }

  @Test func refusesUnsafePathsCredentialsAndUntrustedMutation() throws {
    let fixture = try GitProjectFixture()
    defer { fixture.remove() }
    let base = fixture.remote
    let declined = try fixture.compose(["-f", base, "create"], input: "n\n")
    #expect(declined.code == 130 && declined.output.contains("Trust git://127.0.0.1:"))
    #expect(try fixture.cacheEntries().isEmpty)

    try fixture.write("include: [\"\(base)\"]", to: "include.yml")
    let nestedDeclined = try fixture.compose(["-f", "include.yml", "pull"], input: "n\n")
    #expect(nestedDeclined.code == 130 && nestedDeclined.output.contains("Trust git://127.0.0.1:"))
    #expect(try fixture.cacheEntries().isEmpty)
    let assumed = try fixture.compose(["-f", base + "#absent", "create", "-y"])
    #expect(assumed.code == 1 && assumed.output.contains("does not contain the requested ref"))
    #expect(!assumed.output.contains("Trust git://"))
    let dryRun = try fixture.compose(["-f", "include.yml", "pull", "--dry-run"])
    #expect(dryRun.code == 0, Comment(rawValue: dryRun.output))
    #expect(!dryRun.output.contains("Trust git://"))
    #expect(try fixture.cacheEntries().isEmpty)

    let previews = fixture.directory.appendingPathComponent("previews", isDirectory: true)
    try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: false)
    for (reference, code) in [(base, Int32(0)), (base + "#main:absent.yaml", Int32(1))] {
      let result = try fixture.compose(
        ["-f", reference, "config", "--dry-run", "--quiet"],
        environment: ["TMPDIR": previews.path])
      #expect(result.code == code, Comment(rawValue: result.output))
      #expect(try fixture.cacheEntries().isEmpty)
      #expect(try FileManager.default.contentsOfDirectory(atPath: previews.path).isEmpty)
    }

    _ = try fixture.config(["-f", base])
    let invalid: [(String, String)] = [
      (base + "#absent", "does not contain the requested ref"),
      (base + "#main:absent.yaml", "does not contain the requested Compose file"),
      (base + "#main:/etc/passwd", "relative path"),
      (base + "?subdir=%2e%2e%2fprivate.env", "relative path"),
      (base + "#main:escape.yml", "escapes the Git repository"),
      (base + "#unsafe", "symbolic link outside"),
      (base + "#" + String(repeating: "a", count: 40), "failed to check out the requested"),
      (
        base.replacingOccurrences(of: "git://", with: "git://hidden-user:hidden-password@"),
        "invalid Git Compose reference"
      ),
    ]
    for (reference, message) in invalid {
      let result = try fixture.compose(["-f", reference, "config", "-q"])
      #expect(result.code == 1 && result.output.contains(message), Comment(rawValue: result.output))
      #expect(!result.output.contains("hidden-user") && !result.output.contains("hidden-password"))
      #expect(try fixture.cacheEntries() == [fixture.commit])
    }
    let disabled = try fixture.compose(
      ["-f", base, "config", "-q"], environment: ["COMPOSE_EXPERIMENTAL_GIT_REMOTE": "false"])
    #expect(disabled.code == 1 && disabled.output.contains("git remote resource is disabled"))
    let malformed = try fixture.compose(
      ["-f", base, "config", "-q"], environment: ["COMPOSE_EXPERIMENTAL_GIT_REMOTE": "no"])
    #expect(malformed.code == 1 && malformed.output.contains("expects a boolean value"))
    let providerFile = base + "#main:provider.yml"
    try fixture.write("include: [\"\(providerFile)\"]", to: "provider.yml")
    let provider = try fixture.compose(["-f", "provider.yml", "pull"], input: "yes\n")
    #expect(provider.code == 1, Comment(rawValue: provider.output))
    #expect(provider.output.contains("remote Compose providers require a host"))
    #expect(!provider.output.contains("ran-repository-program"))
  }

  private func service(_ name: String, in project: [String: Any]) -> [String: Any] {
    (project["services"] as? [String: [String: Any]])?[name] ?? [:]
  }
}

private struct GitProjectFixture {
  let directory: URL
  let cache: URL
  let remote: String
  let commit: String
  let tag: String
  private let server: Process
  private let output: Pipe
  private let executable: URL
  private let environment: [String: String]

  init() throws {
    let manager = FileManager.default
    let location = manager.temporaryDirectory.appendingPathComponent(
      "git-project-" + UUID().uuidString)
    try manager.createDirectory(at: location, withIntermediateDirectories: false)
    var setup = false
    defer {
      if !setup { try? manager.removeItem(at: location) }
    }
    directory = location
    cache = location.appendingPathComponent("cache", isDirectory: true)
    executable = try composeExecutable()
    let env = [
      "PATH": "/usr/bin:/bin",
      "PWD": location.path,
      "XDG_CACHE_HOME": cache.path,
      "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null",
      "GIT_AUTHOR_NAME": "Compose Test",
      "GIT_AUTHOR_EMAIL": "compose-test@example.invalid",
      "GIT_COMMITTER_NAME": "Compose Test",
      "GIT_COMMITTER_EMAIL": "compose-test@example.invalid",
    ]
    environment = env

    let repository = location.appendingPathComponent("fixture.git", isDirectory: true)
    let git = URL(fileURLWithPath: "/usr/bin/git")
    func run(_ arguments: [String]) throws -> String {
      let result = try Self.invoke(
        git, arguments: arguments, in: repository, environment: env, input: "")
      try #require(result.code == 0, Comment(rawValue: result.output))
      return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try manager.createDirectory(
      at: repository.appendingPathComponent("modules"), withIntermediateDirectories: true)
    _ = try run(["init", "--quiet", "--template=", "--initial-branch=main"])
    let files = [
      "compose.yaml": "services: {base: {image: alpine:3.23}}",
      "compose.override.yml": "services: {override: {image: alpine}}",
      "escape.yml": "include: [/etc/passwd]",
      "no-defaults.yaml": "include: [{path: modules/without-defaults.yml, env_file: /dev/null}]",
      "modules/without-defaults.yml": "services: {worker: {image: '${PUBLISH_NESTED:-scratch}'}}",
      "modules/compose.yml": """
      include: [nested.yml]
      services:
        child:
          image: busybox:1
          build: .
          env_file: child.env
      """,
      "modules/child.env": "LOCAL=yes\n",
      "modules/nested.yml": "services: {nested: {image: alpine:3}}",
      "modules/.env": "PUBLISH_NESTED=published/nested.yml\n",
      "modules/publish.yml": "include: ['${PUBLISH_NESTED:?missing include scope}']",
      "modules/published/.env": "VALUE=nested\nPRIVATE=private-fixture-value\n",
      "modules/published/nested.yml": """
      services:
        helper:
          extends: {file: "${PUBLISH_GIT_REMOTE}#main:modules/nested.yml", service: nested}
          environment: {VALUE: "${VALUE:?missing nested scope}"}
      """,
      "modules/publish-role.yml": """
      services:
        role:
          image: busybox:1
          env_file: root.env
          pre_start:
            - command: [echo, ready]
              env_file: hook.env
      """,
      "modules/extends-only.yml": """
      include: [unused-include.yml]
      services:
        template:
          image: alpine:3.23
      """,
      "modules/role.yml": """
      services:
        role:
          image: alpine:3.23
          build: .
          env_file: root.env
      """,
      "root.env": "ROOT=yes\n",
      "hook.env": "HOOK=checkout\n",
      "provider.yml": """
      services:
        app:
          image: alpine
          pull_policy: never
          provider: {type: git-fixture}
      """,
      ".env": """
      COMPOSE_PROVIDER_EXECUTABLES='{"git-fixture":"\(repository.path)/docker-git-fixture"}'
      """,
      "docker-git-fixture": "#!/bin/sh\necho ran-repository-program\n",
    ]
    for (name, contents) in files {
      let file = repository.appendingPathComponent(name)
      try manager.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(contents.utf8).write(to: file)
    }
    try manager.setAttributes(
      [.posixPermissions: 0o755],
      ofItemAtPath: repository.appendingPathComponent("docker-git-fixture").path)
    _ = try run(["add", "."])
    _ = try run(["commit", "--quiet", "-m", "Compose fixture"])
    commit = try run(["rev-parse", "HEAD"])
    _ = try run(["tag", "-a", "release", "-m", "Compose release"])
    tag = try run(["rev-parse", "release"])
    _ = try run(["update-ref", "refs/changes/14/head", commit])
    try Data().write(to: repository.appendingPathComponent("untracked"))
    _ = try run(["switch", "--quiet", "-c", "unsafe"])
    try manager.createSymbolicLink(
      atPath: repository.appendingPathComponent("link.yml").path, withDestinationPath: "/etc/passwd"
    )
    _ = try run(["add", "link.yml"])
    _ = try run(["commit", "--quiet", "-m", "Out-of-tree symlink fixture"])
    _ = try run(["switch", "--quiet", "main"])

    let port = try Self.freePort()
    remote = "git://127.0.0.1:\(port)/fixture.git"
    let daemon = Process()
    let diagnostics = Pipe()
    daemon.executableURL = git
    daemon.arguments = [
      "daemon", "--reuseaddr", "--verbose", "--export-all", "--listen=127.0.0.1",
      "--port=\(port)", "--base-path=\(location.path)", location.path,
    ]
    daemon.environment = env
    daemon.standardError = diagnostics
    try daemon.run()
    defer { if !setup && daemon.isRunning { daemon.terminate() } }
    var line = Data()
    while let byte = try diagnostics.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
      if byte == Data([10]) {
        if String(decoding: line, as: UTF8.self).contains("Ready to rumble") {
          setup = true
          break
        }
        line.removeAll(keepingCapacity: true)
      } else {
        line.append(byte)
      }
    }
    try #require(setup, "loopback Git daemon did not start")
    server = daemon
    output = diagnostics
  }

  func remove() {
    if server.isRunning {
      server.terminate()
      server.waitUntilExit()
    }
    try? output.fileHandleForReading.close()
    try? FileManager.default.removeItem(at: directory)
  }

  func write(_ contents: String, to file: String) throws {
    try Data(contents.utf8).write(to: directory.appendingPathComponent(file))
  }

  func cacheEntries() throws -> [String] {
    let root = cache.appendingPathComponent("container-compose/git")
    let manager = FileManager.default
    return manager.fileExists(atPath: root.path)
      ? try manager.contentsOfDirectory(atPath: root.path) : []
  }

  func config(_ leading: [String], environment: [String: String] = [:]) throws -> [String: Any] {
    let result = try compose(leading + ["config", "--format", "json"], environment: environment)
    try #require(result.code == 0, Comment(rawValue: result.output))
    return try #require(
      JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
  }

  func compose(_ arguments: [String], input: String = "", environment: [String: String] = [:])
    throws -> (code: Int32, output: String)
  {
    try Self.invoke(
      executable, arguments: arguments, in: directory,
      environment: self.environment.merging(environment) { _, new in new }, input: input)
  }

  private static func invoke(
    _ executable: URL, arguments: [String], in directory: URL, environment: [String: String],
    input: String
  ) throws -> (code: Int32, output: String) {
    let child = Process()
    let stdin = Pipe()
    let output = Pipe()
    child.executableURL = executable
    child.arguments = arguments
    child.currentDirectoryURL = directory
    child.environment = environment
    child.standardInput = stdin
    child.standardOutput = output
    child.standardError = output
    try child.run()
    try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
    try stdin.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (child.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  private static func freePort() throws -> UInt16 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    try #require(fd >= 0)
    defer { Darwin.close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    var length = socklen_t(address.sin_len)
    let result = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, length) == 0 && Darwin.getsockname(fd, $0, &length) == 0
      }
    }
    try #require(result)
    return UInt16(bigEndian: address.sin_port)
  }
}
