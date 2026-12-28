import Foundation
import Testing

@testable import ComposeKit

@Suite struct NormalizerTests {
  private let directory = URL(fileURLWithPath: "/projects/demo", isDirectory: true)

  private func service(
    _ source: Value, flags: [String: [String]] = [:], environment: [String: String] = [:]
  ) throws -> Value {
    try Normalizer.service(
      source, name: "app", directory: directory, options: Options(command: "config", flags: flags),
      environment: environment)
  }

  @Test func serviceDefaultsAndArgv() throws {
    let actual = try service([
      "image": "alpine", "entrypoint": "", "command": #"printf "%s\n" 'a b' "" a\ b | ignored"#,
      "init": false, "read_only": false,
    ])
    #expect(
      actual == [
        "image": "alpine", "entrypoint": [], "command": ["printf", "%s\n", "a b", "", "a b"],
        "init": false, "networks": ["default": .null],
      ])
    #expect(
      try service(["image": "alpine", "command": [.string("x")], "network_mode": "none"]) == [
        "image": "alpine", "command": ["x"], "entrypoint": .null, "network_mode": "none",
      ])
    #expect(
      try Normalizer.splitCommand("test $(still literal) `also literal`") == [
        "test", "$(still literal)", "`also literal`",
      ])
  }

  @Test func buildContextArgumentsAndOptions() throws {
    let actual = try service(
      [
        "build": [
          "context": "./service/../app", "args": ["SET", "UNSET", "EMPTY=", "PAIR=a=b"],
          "additional_contexts": [
            "local=./extra", "image=docker-image://alpine", "dep=service:other",
          ],
          "labels": ["a=b"], "ssh": ["default", "key=./key"], "provenance": false,
          "secrets": ["token"], "extra_hosts": ["node:[::1]"], "shm_size": "1.5m",
        ]
      ], environment: ["SET": "provided"])
    #expect(
      actual["build"] == [
        "context": "/projects/demo/app", "dockerfile": "Dockerfile",
        "args": ["SET": "provided", "EMPTY": "", "PAIR": "a=b"],
        "additional_contexts": [
          "local": "/projects/demo/extra", "image": "docker-image://alpine", "dep": "service:other",
        ],
        "labels": ["a": "b"], "ssh": ["default", "key=/projects/demo/key"], "provenance": "false",
        "secrets": [["source": "token"]], "extra_hosts": ["node=::1"], "shm_size": "1572864",
      ])
    let remote = try service([
      "build": ["context": "git@example:team/app.git#main", "dockerfile_inline": "FROM alpine"]
    ])
    #expect(
      remote["build"] == [
        "context": "git@example:team/app.git#main", "dockerfile_inline": "FROM alpine",
      ])
  }

  @Test func portsExpandZipAndDeduplicateRanges() throws {
    let actual = try service([
      "ports": [
        80, "80/TCP", "9000-9002:99-101/udp", "[::1]:3000-3001:3030",
        ["target": "77", "published": 8000, "name": "www", "app_protocol": "http"],
      ]
    ])
    #expect(
      actual["ports"] == [
        ["target": 80, "protocol": "tcp", "mode": "ingress"],
        ["target": 100, "published": "9001", "protocol": "udp", "mode": "ingress"],
        ["target": 101, "published": "9002", "protocol": "udp", "mode": "ingress"],
        ["target": 99, "published": "9000", "protocol": "udp", "mode": "ingress"],
        [
          "target": 3030, "published": "3000-3001", "protocol": "tcp", "mode": "ingress",
          "host_ip": "::1",
        ],
        [
          "target": 77, "published": "8000", "protocol": "tcp", "mode": "ingress", "name": "www",
          "app_protocol": "http",
        ],
      ])
  }

  @Test func namedAnonymousAndBindVolumes() throws {
    let actual = try service([
      "volumes": [
        "data:/srv/data:ro,nocopy", "./files:/srv/../files/:rw", "/anonymous",
        ["type": "bind", "source": "./existing", "target": "/existing"],
        ["type": "bind", "source": "./create", "target": "/create", "bind": .object([:])],
        [
          "type": "bind", "source": "./mandatory", "target": "/mandatory",
          "bind": ["create_host_path": false],
        ],
        ["type": "tmpfs", "target": "/tmp", "tmpfs": ["size": "16k", "mode": "0750"]],
        #"C:\dev:D:\files:ro"#,
      ]
    ])
    #expect(
      actual["volumes"] == [
        [
          "type": "volume", "source": "data", "target": "/srv/data", "read_only": true,
          "volume": ["nocopy": true],
        ],
        [
          "type": "bind", "source": "/projects/demo/files", "target": "/files",
          "bind": ["create_host_path": true],
        ],
        ["type": "volume", "target": "/anonymous", "volume": .object([:])],
        ["type": "bind", "source": "/projects/demo/existing", "target": "/existing"],
        [
          "type": "bind", "source": "/projects/demo/create", "target": "/create",
          "bind": ["create_host_path": true],
        ],
        [
          "type": "bind", "source": "/projects/demo/mandatory", "target": "/mandatory",
          "bind": ["create_host_path": false],
        ],
        ["type": "tmpfs", "target": "/tmp", "tmpfs": ["size": "16384", "mode": 488]],
        [
          "type": "bind", "source": #"C:\dev"#, "target": #"D:\files"#, "read_only": true,
          "bind": ["create_host_path": true],
        ],
      ])
  }

  @Test func serviceGraphFilesAndHealthcheck() throws {
    let actual = try service([
      "networks": ["private", "public"], "ipc": "service:ipc", "links": ["cache:redis"],
      "volumes_from": ["seed:ro", "container:external"],
      "depends_on": [
        "db": ["condition": "service_healthy", "required": false], "cache": .object([:]),
      ],
      "configs": [
        "settings", ["source": "other", "mode": "440", "uid": "123", "target": "/other"],
      ],
      "secrets": [
        "token", ["source": "key", "target": "other"], ["source": "explicit", "mode": 256],
      ],
      "healthcheck": [
        "test": "curl -f localhost || exit 1", "interval": "60s", "timeout": "1500ms",
        "start_period": "2m", "start_interval": "500us", "retries": "0",
      ],
      "pull_policy": "if_not_present",
    ])
    #expect(actual["networks"] == ["private": .null, "public": .null])
    #expect(
      actual["depends_on"] == [
        "db": ["condition": "service_healthy", "required": false],
        "cache": ["condition": "service_started", "required": true],
        "ipc": ["condition": "service_started", "required": true, "restart": true],
        "seed": ["condition": "service_started", "required": true],
      ])
    #expect(
      actual["configs"] == [
        ["source": "settings"],
        ["source": "other", "mode": "0440", "uid": "123", "target": "/other"],
      ])
    #expect(
      actual["secrets"] == [
        ["source": "token", "target": "/run/secrets/token"], ["source": "key", "target": "other"],
        ["source": "explicit", "target": "/run/secrets/explicit", "mode": "0400"],
      ])
    #expect(
      actual["healthcheck"] == [
        "test": ["CMD-SHELL", "curl -f localhost || exit 1"], "interval": "1m0s", "timeout": "1.5s",
        "start_period": "2m0s", "start_interval": "500\u{00b5}s", "retries": 0,
      ])
    #expect(actual["pull_policy"] == "missing")
  }

  @Test func deployAndRemainingShortForms() throws {
    let actual = try service([
      "image": "alpine", "dns": "1.1.1.1", "dns_search": "local", "tmpfs": "/scratch",
      "expose": [31, "54-60/udp"], "group_add": [20], "umask": "022",
      "extra_hosts": ["a:127.0.0.2,127.0.0.1", "b=[::1]"],
      "deploy": [
        "restart_policy": ["condition": "on-failure", "max_attempts": 5, "delay": "60s"],
        "resources": [
          "limits": ["memory": "5m", "cpus": "1.5"],
          "reservations": ["devices": [["capabilities": ["gpu"]]]],
        ],
      ],
      "post_start": [["command": "echo 'go now'", "environment": ["A=1", "B"]]],
      "pre_start": [["command": "echo preparing"]],
    ])
    #expect(actual["dns"] == ["1.1.1.1"])
    #expect(actual["dns_search"] == ["local"])
    #expect(actual["tmpfs"] == ["/scratch"])
    #expect(actual["group_add"] == ["20"])
    #expect(actual["extra_hosts"] == ["a=127.0.0.1", "a=127.0.0.2", "b=::1"])
    #expect(actual["expose"] == ["31", "54-60/udp"])
    #expect(actual["umask"] == 18)
    #expect(actual["restart"] == "on-failure:5")
    #expect(actual["deploy"]["restart_policy"]["delay"] == "1m0s")
    #expect(actual["deploy"]["resources"]["limits"] == ["memory": "5242880", "cpus": .double(1.5)])
    #expect(
      actual["deploy"]["resources"]["reservations"]["devices"] == [
        ["capabilities": ["gpu"], "count": -1]
      ])
    #expect(
      actual["post_start"] == [
        ["command": ["echo", "go now"], "environment": ["A": "1", "B": .null]]
      ])
    #expect(actual["pre_start"].array.first?["image"] == "alpine")
    #expect(actual["pre_start"].array.first?["command"] == ["echo", "preparing"])
  }

  @Test func normalizationAndPathResolutionCanBeDisabledIndependently() throws {
    let raw: Value = [
      "build": "./app", "pull_policy": "if_not_present", "volumes": ["./data:/data"],
    ]
    let withoutDefaults = try service(raw, flags: ["no-normalize": []])
    #expect(withoutDefaults["networks"].isNull)
    #expect(withoutDefaults["pull_policy"] == "if_not_present")
    #expect(withoutDefaults["build"] == ["context": "/projects/demo/app"])
    let withoutPaths = try service(raw, flags: ["no-path-resolution": []])
    #expect(withoutPaths["volumes"].array.first?["source"] == "./data")
    #expect(withoutPaths["build"] == ["context": "./app", "dockerfile": "Dockerfile"])
  }

  @Test func unresolvedValuesSurviveModelOnlyConfig() throws {
    let input: Value = [
      "image": "alpine", "command": "echo ${VALUE}", "scale": "${SCALE}",
      "ports": ["${HOST_PORT}:80"], "healthcheck": ["timeout": "${TIMEOUT}"],
    ]
    let model = try service(input, flags: ["no-interpolate": []])
    #expect(
      model == [
        "image": "alpine", "command": "echo ${VALUE}", "scale": "${SCALE}",
        "ports": ["${HOST_PORT}:80"], "healthcheck": ["timeout": "${TIMEOUT}"],
        "networks": ["default": .null],
      ])
  }

  private static let malformed: [(String, Value, String)] = [
    ("command", Value.string("unterminated '\""), "command"),
    ("ports", ["127.0.0.1:8000:81-85"], "ports[0]"),
    ("ports", ["999.0.0.1:8000:81"], "ports[0]"),
    ("volumes", [["type": "bind", "target": "/dir"]], "volumes[0].source"),
    ("volumes", ["source::ro"], "volumes[0]"),
    ("depends_on", ["db": true], "depends_on.db"),
    ("healthcheck", ["interval": "999999999999999h"], "healthcheck.interval"),
    ("healthcheck", ["test": ["UNKNOWN"]], "healthcheck.test"),
    ("build", ["args": [[:]]], "build.args[0]"),
    ("secrets", [["source": "token", "mode": "0999"]], "secrets[0].mode"),
  ]

  @Test(arguments: malformed)
  func malformedInputNamesTheField(field: String, value: Value, path: String) throws {
    let failure = #expect(throws: ComposeError.self) { try service(.object([field: value])) }
    #expect(failure?.description.hasPrefix("services.app." + path) == true)
  }
}
