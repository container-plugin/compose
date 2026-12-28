import CryptoKit
import Foundation
import Testing

@testable import ComposeKit

struct AlphaGenerateCLITests {
  @Test func generatesFromNamedAndStoppedContainers() throws {
    let fixture = try AlphaGenerateFixture()
    defer { fixture.remove() }
    let image = try fixture.image(healthcheck: [
      "Test": ["CMD", "true"], "Interval": 90_000_000_000, "Timeout": 1_500_000_000,
      "Retries": 4, "StartPeriod": 12_000_000_000, "StartInterval": 1_000_000,
    ])
    var worker = fixture.container(
      "worker-1", image: image,
      labels: [
        "com.docker.compose.service": "worker", "com.docker.compose.project": "old",
        "desktop.docker.io/example": "remove", "example.owner": "team",
      ])
    let bind = fixture.directory.appendingPathComponent("bind")
    let secret = fixture.directory.appendingPathComponent("token")
    let secretValue = "file-secret-must-stay-on-disk"
    try Data(secretValue.utf8).write(to: secret)
    worker["configuration"]["mounts"] = [
      [
        "type": ["virtiofs": [:]], "source": .string(bind.path), "destination": "/bind",
        "options": ["ro"],
      ],
      [
        "type": [
          "volume": [
            "name": "storage", "format": "ext4", "cache": ["on": [:]],
            "sync": ["fsync": [:]],
          ]
        ], "source": "/local/storage/volume.img",
        "destination": "/data", "options": [],
      ],
      [
        "type": ["virtiofs": [:]], "source": .string(secret.path),
        "destination": "/run/secrets/token",
        "options": ["ro"],
      ],
      [
        "type": ["virtiofs": [:]], "source": .string(secret.path),
        "destination": "/run/secrets-backup/token",
        "options": ["ro"],
      ],
      [
        "type": ["virtiofs": [:]], "source": .string(secret.path),
        "destination": "/run/secrets/writable",
        "options": ["rw"],
      ],
      ["type": ["tmpfs": [:]], "source": "tmpfs", "destination": "/tmp", "options": []],
    ]
    worker["configuration"]["initProcess"]["environment"] = [
      "PORT=80", "ASSIGNMENT=one=two", "EMPTY=", "LOOKUP",
    ]
    worker["configuration"]["publishedPorts"] = [
      [
        "containerPort": 80, "hostPort": 8080, "hostAddress": "127.0.0.1", "proto": "tcp",
        "count": 2,
      ]
    ]
    worker["configuration"]["networks"] = [
      ["network": "private", "options": ["hostname": "worker-1", "aliases": ["worker"]]]
    ]
    try fixture.write(
      "inventory.json",
      [
        worker, fixture.container("cache", image: image),
        fixture.container("worker-10", image: image),
      ])
    try fixture.write(
      "network.json",
      [
        ["id": "private", "configuration": ["name": "private", "mode": "hostOnly"]]
      ])
    try fixture.write(
      "volume.json",
      [
        [
          "id": "storage",
          "configuration": [
            "name": "storage", "source": "/local/storage/volume.img", "driver": "local",
          ],
        ]
      ])
    let args = ["--name", "new", "--project-dir", "missing-dir", "/worker-1", "cache", "missing"]
    let json = try fixture.invoke(["--format", "json"] + args)
    try #require(json.status == 0, Comment(rawValue: json.error))
    #expect(json.error == "generate command is EXPERIMENTAL\n")
    #expect(!json.output.contains(secretValue))
    let model = try Value.parseJSON(json.output)
    #expect(model["name"] == "new")
    #expect(Set(model["services"].object.keys) == ["cache", "worker"])
    let generated = model["services"]["worker"]
    #expect(generated["scale"] == 1)
    #expect(generated["image"] == "docker.io/library/alpine:3.22")
    #expect(generated["labels"] == ["example.owner": "team"])
    #expect(
      generated["environment"] == [
        "PORT": "80", "ASSIGNMENT": "one=two", "EMPTY": "", "LOOKUP": .null,
      ])
    #expect(
      generated["healthcheck"] == [
        "test": ["CMD", "true"], "interval": "1m30s", "timeout": "1.5s",
        "retries": 4, "start_period": "12s", "start_interval": "1ms",
      ])
    #expect(
      generated["ports"] == [
        ["target": 80, "published": "8080", "host_ip": "127.0.0.1", "protocol": "tcp"],
        ["target": 81, "published": "8081", "host_ip": "127.0.0.1", "protocol": "tcp"],
      ])
    #expect(generated["networks"] == ["private": ["aliases": ["worker"]]])
    #expect(model["networks"] == ["private": ["internal": true]])
    #expect(
      generated["volumes"] == [
        ["type": "bind", "source": .string(bind.path), "target": "/bind", "read_only": true],
        ["type": "volume", "source": "storage", "target": "/data"],
        [
          "type": "bind", "source": .string(secret.path), "target": "/run/secrets-backup/token",
          "read_only": true,
        ],
        ["type": "bind", "source": .string(secret.path), "target": "/run/secrets/writable"],
      ])
    #expect(model["volumes"] == ["storage": [:]])
    #expect(generated["secrets"] == [["source": "token", "target": "/run/secrets/token"]])
    #expect(model["secrets"] == ["token": ["name": "token", "file": .string(secret.path)]])

    let yaml = try fixture.invoke(args, global: ["--dry-run"])
    try #require(yaml.status == 0, Comment(rawValue: yaml.error))
    #expect(try ComposeYAML.parse(yaml.output) == [model])
    #expect(!yaml.output.contains(secretValue))
  }

  @Test func groupsOnlySelectedReplicasAndOmitsUnnamedYAMLProjectName() throws {
    let fixture = try AlphaGenerateFixture()
    defer { fixture.remove() }
    let image = try fixture.image()
    let labels = ["com.docker.compose.service": "worker", "com.docker.compose.project": "old"]
    try fixture.write(
      "inventory.json",
      [
        fixture.container("worker-1", image: image, labels: labels),
        fixture.container("worker-2", image: image, labels: labels),
        fixture.container("worker-3", image: image, labels: labels),
      ])
    let names = ["worker-1", "worker-2", "worker-1"]
    let json = try fixture.invoke(["--format", "json"] + names)
    try #require(json.status == 0, Comment(rawValue: json.error))
    let model = try Value.parseJSON(json.output)
    #expect(
      model == [
        "name": "",
        "services": [
          "worker": [
            "scale": 2, "image": "docker.io/library/alpine:3.22",
            "network_mode": "none",
          ]
        ],
      ])
    let yaml = try fixture.invoke(names)
    try #require(yaml.status == 0, Comment(rawValue: yaml.error))
    #expect(try ComposeYAML.parse(yaml.output) == [["services": model["services"]]])
  }

  @Test func generatedDocumentsReloadLiteralValuesAndReplicaResources() async throws {
    let fixture = try AlphaGenerateFixture()
    defer { fixture.remove() }
    let image = try fixture.image(healthcheck: ["Test": ["CMD-SHELL", #"test "$READY" != "$$""#]])
    let bind = fixture.directory.appendingPathComponent("$DATA")
    let labels = ["com.docker.compose.service": "worker", "example.$KEY": "$LABEL"]
    var first = fixture.container("worker-1", image: image, labels: labels)
    first["configuration"]["initProcess"]["environment"] = ["PAYLOAD=${EXPAND}$$end"]
    first["configuration"]["mounts"] = [
      [
        "type": ["virtiofs": [:]], "source": .string(bind.path), "destination": "/data",
        "options": ["ro"],
      ]
    ]
    first["configuration"]["networks"] = [
      ["network": "private", "options": ["hostname": "worker-1", "aliases": ["worker"]]]
    ]
    let binding: Value = [
      "containerPort": 80, "hostPort": 8080, "hostAddress": "127.0.0.1", "proto": "tcp",
      "count": 1,
    ]
    first["configuration"]["publishedPorts"] = [binding]
    var second = first
    second["id"] = "worker-2"
    second["configuration"]["id"] = "worker-2"
    second["configuration"]["networks"] = [
      ["network": "private", "options": ["hostname": "worker-2", "aliases": ["worker"]]]
    ]
    var secondBinding = binding
    secondBinding["hostPort"] = 8081
    second["configuration"]["publishedPorts"] = [secondBinding]
    try fixture.write(
      "network.json",
      [["id": "private", "configuration": ["name": "private", "mode": "hostOnly"]]])
    try fixture.write("inventory.json", [first, second])
    for format in ["yaml", "json"] {
      let output = try fixture.invoke([
        "--format", format, "--name", "generated", "worker-1", "worker-2",
      ])
      try #require(output.status == 0, Comment(rawValue: output.error))
      let file = fixture.directory.appendingPathComponent("generated.\(format)")
      try output.output.write(to: file, atomically: true, encoding: .utf8)
      var options = Options(command: "config")
      options.flags["file"] = [file.path]
      let project = try await ProjectLoader(
        options: options, environment: ["EXPAND": "wrong", "READY": "wrong", "DATA": "wrong"],
        directory: fixture.directory
      ).load()
      let service = project.model["services"]["worker"]
      #expect(service["scale"] == 2)
      #expect(service["environment"]["PAYLOAD"] == "${EXPAND}$$end")
      #expect(service["labels"]["example.$KEY"] == "$LABEL")
      #expect(service["healthcheck"]["test"] == ["CMD-SHELL", #"test "$READY" != "$$""#])
      #expect(service["volumes"].array.count == 1)
      #expect(service["volumes"].array.first?["source"] == .string(bind.path))
      #expect(service["ports"].array.count == 1)
      #expect(service["ports"].array.first?["published"] == "8080-8081")
      #expect(service["networks"]["private"]["aliases"] == ["worker"])
      #expect(project.model["networks"]["private"]["internal"] == true)
    }

    second["configuration"]["networks"] = []
    try fixture.write("inventory.json", [first, second])
    let differing = try fixture.invoke(["worker-1", "worker-2"])
    #expect(differing.status == 1)
    #expect(differing.output.isEmpty)
    #expect(differing.error.contains("selected replicas differ"))
  }

  @Test func reportsUnavailableMetadataWithoutWritingAPartialDocument() throws {
    let fixture = try AlphaGenerateFixture()
    defer { fixture.remove() }
    let healthy = try fixture.image()
    var missingNetwork = fixture.container("network", image: healthy)
    missingNetwork["configuration"]["networks"] = [["network": "missing", "options": [:]]]
    let unverified = "sha256:" + String(repeating: "f", count: 64)
    try fixture.write(
      "inventory.json",
      [
        fixture.container("web", image: healthy), fixture.container("bad-image", image: unverified),
        missingNetwork,
      ])
    for (flags, message) in [
      ([], "at least one container must be specified"),
      (["missing"], "no container(s) found with the following name(s): missing"),
      (["--format", "xml", "web"], "unsupported format \"xml\""),
      (["web", "bad-image"], "unavailable image configuration"),
      (["web", "network"], "cannot verify Apple network metadata for missing"),
    ] {
      let result = try fixture.invoke(flags)
      #expect(result.status == 1)
      #expect(result.output.isEmpty)
      #expect(result.error.contains("generate command is EXPERIMENTAL"))
      #expect(result.error.contains(message), Comment(rawValue: result.error))
    }
  }
}

private struct AlphaGenerateFixture {
  let directory: URL
  private let executable: URL

  init() throws {
    executable = try composeExecutable()
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      try FileManager.default.createDirectory(
        at: directory.appendingPathComponent("content/blobs/sha256"),
        withIntermediateDirectories: true)
      let script = directory.appendingPathComponent("container")
      try Self.script.write(to: script, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
      try "services: [malformed\n".write(
        to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
      try write("status.json", ["paths": ["appRoot": .string(directory.path)]])
      try write("network.json", [])
      try write("volume.json", [])
    } catch {
      remove()
      throw error
    }
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ file: String, _ data: Value) throws {
    try Data(data.json().utf8).write(to: directory.appendingPathComponent(file))
  }

  private func blob(_ value: Value) throws -> Value {
    let data = Data(try value.json().utf8)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try data.write(to: directory.appendingPathComponent("content/blobs/sha256/" + digest))
    return ["size": .int(data.count), "digest": .string("sha256:" + digest)]
  }

  func image(healthcheck: Value = .null) throws -> String {
    var config = try blob(["config": ["Healthcheck": healthcheck]])
    config["mediaType"] = "application/vnd.oci.image.config.v1+json"
    var manifest = try blob(["schemaVersion": 2, "config": config, "layers": []])
    manifest["mediaType"] = "application/vnd.oci.image.manifest.v1+json"
    manifest["platform"] = ["architecture": "arm64", "os": "linux"]
    let index = try blob(["schemaVersion": 2, "manifests": [manifest]])
    return try #require(index["digest"].string)
  }

  func container(_ id: String, image: String, labels: [String: String] = [:]) -> Value {
    [
      "id": .string(id), "status": ["state": "stopped"],
      "configuration": [
        "id": .string(id),
        "image": [
          "reference": "docker.io/library/alpine:3.22", "descriptor": ["digest": .string(image)],
        ],
        "labels": .object(labels.mapValues(Value.string)),
        "initProcess": ["environment": []], "platform": ["os": "linux", "architecture": "arm64"],
        "mounts": [], "publishedPorts": [], "networks": [],
      ],
    ]
  }

  func invoke(_ flags: [String], global: [String] = []) throws
    -> (status: Int32, output: String, error: String)
  {
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = directory
    child.arguments = global + ["alpha", "generate"] + flags
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "GEN_FIXTURE": directory.path,
      "COMPOSE_PROJECT_NAME": "ignored",
    ]
    let output = Pipe()
    let errorFile = directory.appendingPathComponent("stderr.log")
    try Data().write(to: errorFile)
    let errors = try FileHandle(forWritingTo: errorFile)
    defer { try? errors.close() }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = errors
    try child.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (
      child.terminationStatus, String(decoding: data, as: UTF8.self),
      try String(contentsOf: errorFile, encoding: .utf8)
    )
  }

  private static let script = #"""
    #!/bin/sh
    set -eu
    case "$*" in
      'list --all --format json') exec /bin/cat "$GEN_FIXTURE/inventory.json" ;;
      'system status --format json') exec /bin/cat "$GEN_FIXTURE/status.json" ;;
      'network inspect -- '*) exec /bin/cat "$GEN_FIXTURE/network.json" ;;
      'volume inspect -- '*) exec /bin/cat "$GEN_FIXTURE/volume.json" ;;
      *) printf 'unexpected Apple CLI call: %s\n' "$*" >&2; exit 91 ;;
    esac
    """#
}
