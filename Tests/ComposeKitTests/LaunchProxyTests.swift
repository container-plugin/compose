import Foundation
import Testing

@testable import ComposeKit

struct LaunchProxyTests {
  private static let proxy = "http://fixture:proxy-canary@proxy.invalid?token=a=b"

  @Test func createAppliesDefaultsWithoutExposingThemInArgumentsOrChangingHashes() throws {
    let fixture = try makeFixture()
    defer { fixture.remove() }
    try fixture.write(
      "service.env",
      "HTTP_PROXY=masked\nhttps_proxy=service-file\nFROM_PROXY=${ftp_proxy:-unset}\nFTP_PROXY\n")
    let empty = ["DOCKER_CONFIG": "unconfigured"]
    let preview = try fixture.invoke(["--dry-run", "create"])
    #expect(preview.status == 0)
    #expect(!preview.error.contains("proxy-canary"))
    #expect(
      !FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("argv").path)
    )
    for flags in [["--format=json"], ["--hash", "app"]] {
      #expect(
        try fixture.succeed(["config"] + flags)
          == fixture.succeed(["config"] + flags, environment: empty))
    }

    let baseline = try fixture.invoke(["create"], environment: empty)
    #expect(baseline.status == 88)
    let baselineArguments = try contents("argv", in: fixture).split(separator: "\n")
    let hash = try #require(
      baselineArguments.first { $0.hasPrefix("com.docker.compose.config-hash=") })
    let result = try fixture.invoke(["create"])
    #expect(result.status == 88)
    #expect(result.error.contains("fixture create error | [redacted] |"))
    #expect(!result.error.contains("proxy-canary"))
    #expect(!result.output.contains("proxy-canary"))
    let arguments = try contents("argv", in: fixture)
    #expect(arguments.split(separator: "\n").contains(hash))
    #expect(!arguments.contains("proxy-canary"))
    #expect(
      try guestEnvironment(in: fixture) == [
        "HTTP_PROXY=service", "http_proxy=\(Self.proxy)", "HTTPS_PROXY=https://default.invalid",
        "https_proxy=service-file", "FTP_PROXY=\(Self.proxy)", "ftp_proxy=\(Self.proxy)",
        "ALL_PROXY=socks5://default.invalid", "all_proxy=socks5://default.invalid",
        "NO_PROXY=", "no_proxy=.default.invalid", "Http_Proxy=mixed", "FROM_PROXY=unset",
      ])
  }

  @Test func runAppliesOverridesAndPreservesGuestBinaryStreams() throws {
    let fixture = try makeFixture()
    defer { fixture.remove() }
    try fixture.write(
      "first.env", "http_proxy=first\nHTTP_PROXY=masked\nno_proxy=$HTTP_PROXY\nNO_PROXY=\n")
    try fixture.write("second.env", "http_proxy=second\n")
    let environment = ["https_proxy": "host-value", "ALL_PROXY": "ambient-not-a-default"]
    let common = [
      "--env-from-file", "first.env", "--env-from-file", "second.env",
      "-e", "HTTP_PROXY=cli", "-e", "https_proxy", "-e", "FTP_PROXY", "app",
    ]
    let attached = try fixture.invokeBytes(
      ["--progress", "quiet", "run", "--no-deps", "--rm", "-T", "--name", "proxy-test"] + common,
      environment: environment)
    #expect(attached.status == 88)
    let expectedBytes = Data(Self.proxy.utf8)
    #expect(attached.output == Data([0, 255]) + expectedBytes + Data([10]))
    #expect(attached.error == Data([255, 0]) + expectedBytes + Data([13]))
    let expectedEnvironment: Set<String> = [
      "HTTP_PROXY=cli", "http_proxy=first", "HTTPS_PROXY=https://default.invalid",
      "https_proxy=host-value", "FTP_PROXY=\(Self.proxy)", "ftp_proxy=\(Self.proxy)",
      "ALL_PROXY=socks5://default.invalid", "all_proxy=socks5://default.invalid",
      "NO_PROXY=", "no_proxy=cli", "Http_Proxy=mixed",
    ]
    #expect(try guestEnvironment(in: fixture) == expectedEnvironment)
    #expect(try !contents("argv", in: fixture).contains("proxy-canary"))
    let detached = try fixture.invoke(
      ["run", "--no-deps", "--detach", "--name", "proxy-test"] + common,
      environment: environment)
    #expect(detached.status == 88)
    #expect(detached.error.contains("fixture create error | [redacted] |"))
    #expect(try guestEnvironment(in: fixture) == expectedEnvironment)
    #expect(try !contents("argv", in: fixture).contains("proxy-canary"))
  }

  @Test(arguments: ["create", "attached", "detached"])
  func explicitGuestProxiesDoNotReplaceBackendProcessProxies(_ launch: String) throws {
    let fixture = try makeFixture()
    defer { fixture.remove() }
    try fixture.write("service.env", "https_proxy=from-service-env-canary\nall_proxy=\n")
    try fixture.write(
      "compose.yaml",
      """
      name: base
      services:
        app:
          image: example.invalid/proxy-fixture:local
          network_mode: none
          pull_policy: never
          env_file: service.env
          environment: {HTTP_PROXY: from-service-map-canary}
          entrypoint: /bin/true
          command: [--env, PASSTHROUGH_ONLY]
      """)
    try fixture.write("run.env", "HTTPS_PROXY=from-run-env-canary\n")
    let environment = [
      "DOCKER_CONFIG": "unconfigured", "HTTP_PROXY": "host-http", "https_proxy": "host-https",
      "HTTPS_PROXY": "", "FTP_PROXY": "host-ftp",
    ]
    let runOptions = ["--env-from-file", "run.env", "-e", "ftp_proxy=from-run-flag-canary", "app"]
    var arguments = ["create"]
    if launch != "create" {
      arguments =
        ["run", "--no-deps", "--name", "proxy-test"]
        + (launch == "attached" ? ["-T", "--rm"] : ["--detach"]) + runOptions
    }
    let result = try fixture.invoke(arguments, environment: environment)
    #expect(result.status == 88)
    let base: Set<String> = [
      "HTTP_PROXY=from-service-map-canary", "https_proxy=from-service-env-canary", "all_proxy=",
    ]
    let extra: Set<String> = ["HTTPS_PROXY=from-run-env-canary", "ftp_proxy=from-run-flag-canary"]
    #expect(try guestEnvironment(in: fixture) == (launch == "create" ? base : base.union(extra)))
    #expect(try contents("host-proxies", in: fixture) == "host-http|host-https||host-ftp|absent\n")
    #expect(try !contents("argv", in: fixture).contains("-canary"))
    if launch != "attached" {
      #expect(result.error.contains(" | [redacted] |"))
      #expect(!result.error.contains("-canary"))
    }
    let proxyPath = try contents("proxy-file-path", in: fixture)
    #expect(!FileManager.default.fileExists(atPath: proxyPath))
  }

  @Test(arguments: ["host", "context", "ssh", "empty", "null"])
  func launchSelectsOneDockerProxyRow(_ route: String) throws {
    let fixture = try makeFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      name: base
      services:
        app: {image: example.invalid/proxy-fixture:local, network_mode: none, pull_policy: never}
      """)
    try fixture.write(
      ".docker/contexts/meta/\(digest("context"))/meta.json",
      #"{"Endpoints":{"docker":{"Host":"tcp://127.0.0.1:2"}}}"#)
    let selectors = [
      "host": ["DOCKER_HOST": "tcp://127.0.0.1:1", "DOCKER_CONTEXT": "context"],
      "context": ["DOCKER_CONTEXT": "context"],
      "ssh": ["DOCKER_HOST": "ssh://fixture@remote.invalid"],
      "empty": ["DOCKER_HOST": "tcp://127.0.0.1:3"],
      "null": ["DOCKER_HOST": "tcp://127.0.0.1:4"],
    ]
    let environment = try #require(selectors[route])
    let result = try fixture.invoke(["create"], environment: environment)
    #expect(result.status == 88)
    let expected: Set<String>
    if route == "empty" || route == "null" {
      expected = []
    } else {
      let proxy = "http://\(route).invalid"
      expected = ["HTTP_PROXY=\(proxy)", "http_proxy=\(proxy)"]
    }
    #expect(try guestEnvironment(in: fixture) == expected)
    #expect(try !contents("argv", in: fixture).contains("http://"))
  }

  @Test(arguments: [
    #"{"proxies":{"default":{"httpProxy":"http://default.invalid"},"tcp://unused.invalid:2375":null}}"#,
    #"{"proxies":{"default":{"httpProxy":"http://default.invalid","httpsProxy":null}}}"#,
    #"{"proxies":{"default":{"httpProxy":"http://default.invalid","extension":{}}}}"#,
  ])
  func launchKeepsUsableDockerProxyFields(_ configuration: String) throws {
    let fixture = try makeFixture()
    defer { fixture.remove() }
    try fixture.write(".docker/config.json", configuration)
    try fixture.write(
      "compose.yaml",
      """
      name: base
      services:
        app: {image: example.invalid/proxy-fixture:local, network_mode: none, pull_policy: never}
      """)
    let result = try fixture.invoke(["create"])
    #expect(result.status == 88)
    #expect(
      try guestEnvironment(in: fixture) == [
        "HTTP_PROXY=http://default.invalid", "http_proxy=http://default.invalid",
      ])
  }

  private func makeFixture() throws -> EnvironmentControlsFixture {
    let fixture = try EnvironmentControlsFixture()
    do {
      try fixture.write(
        "compose.yaml",
        """
        name: base
        services:
          app:
            image: example.invalid/proxy-fixture:local
            network_mode: none
            pull_policy: never
            entrypoint: /bin/true
            command: [--env, PASSTHROUGH_ONLY]
            env_file: service.env
            environment: {HTTP_PROXY: service, NO_PROXY: "", Http_Proxy: mixed}
        """)
      try fixture.write("service.env", "")
      try fixture.write(
        ".docker/config.json",
        """
        {"proxies":{
          "default":{"httpProxy":"\(Self.proxy)","httpsProxy":"https://default.invalid",
                     "noProxy":".default.invalid","ftpProxy":"\(Self.proxy)",
                     "allProxy":"socks5://default.invalid"},
          "tcp://127.0.0.1:1":{"httpProxy":"http://host.invalid"},
          "tcp://127.0.0.1:2":{"httpProxy":"http://context.invalid"},
          "tcp://127.0.0.1:3":{},
          "tcp://127.0.0.1:4":null,
          "ssh://fixture@remote.invalid":{"httpProxy":"http://wrong.invalid"},
          "http://docker.example.com":{"httpProxy":"http://ssh.invalid"}
        }}
        """)
      try fixture.write("container", Self.container)
      return fixture
    } catch {
      fixture.remove()
      throw error
    }
  }

  private func contents(_ name: String, in fixture: EnvironmentControlsFixture) throws -> String {
    try String(contentsOf: fixture.directory.appendingPathComponent(name), encoding: .utf8)
  }

  private func guestEnvironment(in fixture: EnvironmentControlsFixture) throws -> Set<String> {
    let lines = try contents("guest-env", in: fixture).split(separator: "\n").map(String.init)
    return Set(lines.filter { !$0.hasPrefix("HOSTNAME=") })
  }

  private static let container = #"""
    #!/bin/sh
    set -eu
    verb=$1
    shift
    case "$verb" in
      create|run)
        printf '%s\n' "$@" >argv
        : >guest-env
        printf '%s|%s|%s|%s|%s\n' "${HTTP_PROXY-absent}" "${https_proxy-absent}" \
          "${HTTPS_PROXY-absent}" "${FTP_PROXY-absent}" "${ftp_proxy-absent}" >host-proxies
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --env) entry=$2; shift ;;
            --env=*) entry=${1#*=} ;;
            --env-file)
              [ "$(stat -f '%Lp' "$2")" = 600 ] || exit 96
              printf '%s' "$2" >proxy-file-path
              cat "$2" >>guest-env
              shift 2
              continue
              ;;
            --name|--label|--network|--entrypoint|--progress) shift 2; continue ;;
            --interactive|--tty|--no-dns|--rm) shift; continue ;;
            example.invalid/proxy-fixture:local) break ;;
            *) exit 92 ;;
          esac
          case "$entry" in
            *=*) ;;
            *)
              if value=$(printenv "$entry"); then
                entry="$entry=$value"
              else
                shift
                continue
              fi
              ;;
          esac
          printf '%s\n' "$entry" >>guest-env
          shift
        done
        [ "$#" -gt 0 ] || exit 93
        guest_ftp_proxy=$(sed -n 's/^ftp_proxy=//p' guest-env)
        guest_http_proxy=$(sed -n 's/^HTTP_PROXY=//p' guest-env)
        if [ "$verb" = run ]; then
          [ "$#" -eq 3 ] && [ "$2" = --env ] && [ "$3" = PASSTHROUGH_ONLY ] || exit 94
          printf '\000\377%s\n' "$guest_ftp_proxy"
          printf '\377\000%s\r' "$guest_ftp_proxy" >&2
        else
          printf 'fixture create error | %s | %s |\n' "$guest_ftp_proxy" "$guest_http_proxy" >&2
        fi
        exit 88
        ;;
    esac
    case "${HTTP_PROXY-}${http_proxy-}${FTP_PROXY-}${ftp_proxy-}${ALL_PROXY-}" in
      *proxy-canary*|*default.invalid*) exit 95 ;;
    esac
    case "$verb" in
      list|network|volume) printf '[]\n' ;;
      image) printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]} ]\n' 1 ;;
      *) exit 91 ;;
    esac
    """#
}
