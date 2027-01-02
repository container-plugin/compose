import CryptoKit
import Foundation
import Network
import Synchronization
import Testing

@testable import ComposeKit

struct PublishTests {
  @Test func explicitOCIPluginContractRejectsUnexpectedResults() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let executable = stack.directory.appendingPathComponent("oci")
    let bytes = Data("fixture blob".utf8)
    let expected = "sha256:" + digest("fixture blob")
    let media = "application/vnd.oci.image.manifest.v1+json"
    let cases: [(String, Int, String, String)] = [
      ("valid", 0, "{\"contractVersion\":2,\"digest\":\"\(expected)\"}", ""),
      ("wrongDigest", 0, "{\"contractVersion\":2,\"digest\":\"wrong\"}", ""),
      ("tagRejected", 1, "", "{\"contractVersion\":2,\"code\":\"tagRejected\",\"httpStatus\":415}"),
      (
        "authRejected", 1, "", "{\"contractVersion\":2,\"code\":\"tagRejected\",\"httpStatus\":401}"
      ),
      ("ambiguous", 1, "", "{\"contractVersion\":2,\"code\":\"operationFailed\"}"),
      ("malformed", 1, "", "fixture-diagnostic"),
    ]
    for (name, status, stdout, stderr) in cases {
      try stack.write(
        """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          printf '%s\\n' '{"contractVersion":2,"name":"oci","packageVersion":"dev"}'
          exit 0
        fi
        if [ "$1" = "--capabilities" ]; then
          printf '%s\\n' '{"contractVersion":2,"capabilities":["artifact-publish-v1"]}'
          exit 0
        fi
        printf '%s' '\(stdout)'
        printf '%s' '\(stderr)' >&2
        exit \(status)
        """, file: "oci")
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: executable.path)
      let plugin = try OCIPluginTransport(
        path: executable.path, origin: "https://registry.invalid", repository: "example/project",
        tokenOrigin: nil, caFile: nil, authorization: nil)
      do {
        try plugin.push(
          bytes, digest: expected, size: Int64(bytes.count), mediaType: media, tag: "test")
        #expect(name == "valid")
      } catch let error as OCIPluginTransport.TagRejected {
        #expect(name == "tagRejected" && error.status == 415)
      } catch {
        #expect(name != "valid" && name != "tagRejected")
      }
    }
  }

  @Test func explicitOCIPluginRejectsOlderContractBeforeTransfer() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let executable = stack.directory.appendingPathComponent("oci")
    try stack.write(
      #"""
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        printf '%s\n' '{"contractVersion":2,"name":"oci","packageVersion":"dev"}'
        exit 0
      fi
      exit 1
      """#, file: "oci")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    #expect(throws: ComposeError.self) {
      try OCIPluginTransport(
        path: executable.path, origin: "https://registry.invalid", repository: "example/project",
        tokenOrigin: nil, caFile: nil, authorization: nil)
    }
  }

  @Test func publishWarnsForRejectedImagePushButRequiresRequestedDigests() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let registry = try PublicationRegistry()
    defer { registry.close() }
    let port = try #require(registry.port)
    let host = "127.0.0.1:\(port)"
    let one = "\(host)/good:one"
    let two = "\(host)/good:two"
    let denied = "\(host)/denied:release"
    try stack.write(
      """
      services:
        good: {image: '\(one)', build: {context: ., tags: ['\(two)']}}
        denied: {image: '\(denied)', build: .}
        external: {provider: {type: fixture}}
      """)
    let config = "{}"
    let configDigest = "sha256:" + digest(config)
    let manifest = """
      {"schemaVersion":2,"config":{"digest":"\(configDigest)","size":2,      "mediaType":"application/vnd.oci.image.config.v1+json"},"layers":[]}
      """
    let manifestDigest = "sha256:" + digest(manifest)
    for (bytes, hash) in [(config, digest(config)), (manifest, digest(manifest))] {
      try stack.write(bytes, file: "content/blobs/sha256/\(hash)")
    }
    let images: Value = .array(
      [one, two, denied].map { tag in
        [
          "configuration": [
            "name": .string(tag),
            "descriptor": [
              "digest": .string(manifestDigest),
              "size": .int(manifest.utf8.count),
              "mediaType": "application/vnd.oci.image.manifest.v1+json",
            ],
          ],
          "variants": [],
        ]
      })
    try stack.write(try images.json(), file: "images.json")
    try stack.write(
      #"""
      #!/bin/sh
      case "$1 $2" in
        'system status') printf '{"paths":{"appRoot":"%s"}}\n' "$PWD" ;;
        'image list') exec cat images.json ;;
        *) exit 97 ;;
      esac
      """#, file: "container")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700],
      ofItemAtPath: stack.directory.appendingPathComponent("container").path)
    let environment = ["PATH": "\(stack.directory.path):/usr/bin:/bin"]
    let args = ["--progress=json", "publish", "--insecure-registry", "--yes"]
    let published = try stack.run(
      args + ["\(host)/project:release"], environment: environment, registry: registry)
    try #require(published.code == 0, Comment(rawValue: published.log))
    let events = try published.log.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("{") }
      .map { try Value.parseJSON(String($0)) }
    #expect(
      events.filter { $0["id"] == .string(denied) }.map { $0["status"] }
        == ["Working", "Warning"])
    let refusal = "refusing insecure credential exchange:"
    #expect(
      events.first { $0["id"] == .string(denied) && $0["status"] == "Warning" }?["details"]
        .string?.contains(refusal) == true)
    for tag in [one, two] {
      #expect(
        events.filter { $0["id"] == .string(tag) }.map { $0["status"] }
          == ["Working", "Done"])
    }
    let shared = events.filter { $0["id"] == .string(String(digest(config).prefix(12))) }
    #expect(shared.count == 2 && shared.allSatisfy { $0["status"] == "Done" })
    #expect(Set(shared.compactMap { $0["parent_id"].string }) == [one, two])
    let deniedBlob = "HEAD /v2/denied/blobs/\(configDigest)"
    let deniedLookup = "HEAD /v2/denied/manifests/release"
    let requests = registry.requests.withLock { $0 }
    #expect(requests.filter { $0.contains("/v2/denied/") } == [deniedBlob])
    for manifest in ["good/manifests/one", "good/manifests/two", "project/manifests/release"] {
      #expect(requests.contains("PUT /v2/\(manifest)"))
    }

    for (flag, tag) in [("--resolve-image-digests", "digests"), ("--app", "application")] {
      let start = registry.requests.withLock { $0.count }
      let failed = try stack.run(
        args + [flag, "\(host)/project:\(tag)"], environment: environment, registry: registry)
      #expect(failed.code != 0)
      let events = try failed.log.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("{") }
        .map { try Value.parseJSON(String($0)) }
      #expect(
        events.contains {
          $0["error"] == true && $0["message"].string?.contains(refusal) == true
        })
      let requests = registry.requests.withLock { $0.dropFirst(start) }
      #expect(requests.filter { $0.contains("/v2/denied/") } == [deniedBlob, deniedLookup])
      #expect(!requests.contains("PUT /v2/project/manifests/\(tag)"))
    }
  }

  @Test func publishReadsStdinWithItsComposeOverride() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write("services: {web: {labels: {mode: override}}}", file: "override.yaml")
    let yaml = """
      services:
        web:
          image: alpine
          environment: {SECRET: "$PUBLISH_TEST_SECRET"}
      """
    let args = ["-f", "-", "-f", "override.yaml", "publish", "--dry-run", "127.0.0.1:1/stdin"]
    let result = try stack.run(args, input: yaml)
    #expect(result.code == 0 && result.log.contains("2 source layers"))
    #expect(!result.log.contains("host-only-value"))
  }

  @Test func publishRequiresConsentForSensitiveStdinDeclarations() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let yaml = """
      services:
        web:
          image: alpine
          environment: {API_TOKEN: synthetic-test-secret}
      """
    let args = ["-f", "-", "publish", "--dry-run", "127.0.0.1:1/stdin"]
    let declined = try stack.run(args, input: yaml)
    #expect(declined.code == 130 && declined.log.contains("API_TOKEN"))
    #expect(!declined.log.contains("synthetic-test-secret"))
    let approved = try stack.run(args + ["--yes"], input: yaml)
    #expect(approved.code == 0 && approved.log.contains("1 source layers"))
  }

  @Test func nestedOCIReferencesHonorTheDisableSwitchAndRejectCredentials() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let references = [
      (
        "oci://127.0.0.1:1/project:tag", "OCI remote resource is disabled",
        ["COMPOSE_EXPERIMENTAL_OCI_REMOTE": "false"]
      ),
      ("oci://fixture-user:fixture-password@127.0.0.1:1/project:tag", "invalid OCI reference", [:]),
    ]
    for (reference, diagnostic, environment) in references {
      for yaml in [
        "include: [\(reference)]",
        "services: {web: {extends: {file: \(reference), service: template}}}",
      ] {
        try stack.write(yaml)
        for arguments in [
          ["config", "-q"], ["publish", "--dry-run", "--yes", "127.0.0.1:1/project:tag"],
        ] {
          let result = try stack.run(arguments, environment: environment)
          #expect(result.code == 1 && result.log.contains(diagnostic))
          #expect(!result.log.contains("fixture-user") && !result.log.contains("fixture-password"))
        }
      }
    }
  }

  @Test func warnsAboutHostDevicesEvenWhenAVolumeWasOverriddenOrUnused() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write(
      """
      services: {app: {image: alpine}}
      volumes:
        data:
          driver_opts: {type: none, o: "bind,ro", device: ./private-project-data}
      """)
    let pending = try stack.run(["publish", "--dry-run", "demo"])
    #expect(pending.code == 130 && pending.log.contains("volumes.data.driver_opts.device"))
    #expect(!pending.log.contains("private-project-data"))
    let confirmed = try stack.run(["publish", "--dry-run", "-y", "demo"])
    #expect(confirmed.code == 0 && confirmed.log.contains("1 source layers"))
    #expect(!confirmed.log.contains("private-project-data"))
  }

  @Test func initializationFilesFollowThePublicationRules() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write("MODE=init-only\n", file: "init.env")
    for field in ["env_file", "label_file"] {
      try stack.write(
        """
        services:
          web:
            image: alpine
            pre_start:
              - command: [setup]
                \(field): init.env
        """)
      let result = try stack.run(["publish", "--dry-run", "demo"])
      #expect(result.code == 130)
      #expect(result.log.contains("pre_start") && result.log.contains(field))
      #expect(!result.log.contains("init-only"))
      let approved = try stack.run(["publish", "--dry-run", "-y", "demo"])
      #expect(approved.code == 0)
      #expect(approved.log.contains(field == "env_file" ? "1 source layers" : "2 source layers"))
    }
  }

  @Test func remoteSelectionHonorsExplicitFilesAndDotenvBeforeConnecting() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write("services: {app: {image: alpine}}")
    try stack.write(
      """
      COMPOSE_FILE=oci://127.0.0.1:1/never:contact
      COMPOSE_EXPERIMENTAL_OCI_REMOTE=false
      """, file: ".env")
    let fromDotenv = try stack.run(["config", "-q"])
    #expect(fromDotenv.code == 1 && fromDotenv.log.contains("OCI remote resource is disabled"))
    let local = try stack.run(["-f", "compose.yaml", "config", "-q"])
    #expect(local.code == 0)
    let fromFlag = try stack.run(["-f", "oci://127.0.0.1:1/never:contact", "config", "-q"])
    #expect(fromFlag.code == 1 && fromFlag.log.contains("OCI remote resource is disabled"))
  }

  @Test func rejectsInlineRegistryCredentialsWithoutPrintingThem() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let reference = "fixture-user:fixture-password@127.0.0.1:1/project:tag"
    for arguments in [
      ["-f", "oci://" + reference, "config", "-q"],
      ["publish", reference],
    ] {
      let result = try stack.run(arguments)
      #expect(result.code == 1 && result.log.contains("invalid OCI reference"))
      #expect(!result.log.contains("fixture-user") && !result.log.contains("fixture-password"))
    }
  }

  @Test func overriddenServiceDeclarationsStillRequireConsent() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write("services: {app: {image: alpine}}")
    try stack.write(
      """
      services:
        app: !override
          image: alpine
          env_file: app.env
      """, file: "compose.override.yaml")
    try stack.write("MODE=private-file-value\n", file: "app.env")
    let result = try stack.run(["publish", "--dry-run", "demo"])
    #expect(result.code == 130 && result.log.contains("env_file"))
    #expect(!result.log.contains("private-file-value"))
  }

  @Test func publishingValidatesEveryProfileAndTheDestinationBeforeNetworkAccess() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write(
      """
      services:
        web: {image: alpine}
        private: {build: ., profiles: [extra]}
      """)
    let refused = try stack.run(["publish", "-y", "--dry-run", "example/project"])
    #expect(refused.code == 1 && refused.log.contains("private"))
    #expect(refused.log.contains("without an image"))
    try stack.write("services: {web: {image: alpine}}")
    for arguments in [
      ["--oci-version", "2.0", "demo"], ["bad repository"], [], ["a", "b"],
      ["demo@sha256:" + String(repeating: "1", count: 64)],
    ] {
      let result = try stack.run(["publish", "--dry-run", "-y"] + arguments)
      #expect(result.code != 0 && !result.log.isEmpty)
    }
    for version in ["1.0", "1.1"] {
      let result = try stack.run([
        "publish", "--dry-run", "--oci-version", version, "example/project",
      ])
      #expect(result.code == 0 && result.log.contains("example/project"))
    }
  }

  @Test func sensitiveDeclarationsRequireConsentWithoutPrintingValues() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write(
      """
      services:
        web:
          extends: {file: parent.yaml, service: parent}
          env_file: private.env
      """)
    try stack.write(
      """
      services:
        parent:
          image: alpine
          environment: {DB_PASSWORD: never-print-this}
      """, file: "parent.yaml")
    try stack.write("API_TOKEN=private-file-value\n", file: "private.env")
    let command = ["publish", "--dry-run", "127.0.0.1:1/never/contact"]
    let declined = try stack.run(command)
    #expect(declined.code == 130)
    #expect(declined.log.contains("env_file") && declined.log.contains("DB_PASSWORD"))
    #expect(
      !declined.log.contains("never-print-this") && !declined.log.contains("private-file-value"))
    let confirmed = try stack.run(command + ["--with-env", "--yes"])
    #expect(confirmed.code == 0 && confirmed.log.contains("dry-run"))
    #expect(
      !confirmed.log.contains("never-print-this") && !confirmed.log.contains("private-file-value"))
  }

  @Test func publishingDoesNotSubstituteHostSecrets() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let command = ["publish", "--dry-run", "demo"]
    try stack.write(
      """
      services:
        app:
          image: alpine
          environment: {SECRET: "$PUBLISH_TEST_SECRET"}
          ports: ["${PORT:-1234}:80"]
      """)
    let result = try stack.run(command)
    #expect(result.code == 0 && !result.log.contains("host-only-value"))
  }

  @Test func publishingScansEveryParentInAnExtendsChain() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write("services: {app: {extends: {file: parents/middle.yaml, service: middle}}}")
    try stack.write(
      """
      services:
        middle:
          extends: {file: base.yaml, service: base}
          labels: {ci.token: "$PUBLISH_TEST_SECRET"}
      """, file: "parents/middle.yaml")
    try stack.write(
      """
      services:
        base:
          image: alpine
          labels: [ci.token=fixture-grandparent-value]
      """, file: "parents/base.yaml")

    let command = ["publish", "--dry-run", "127.0.0.1:1/project:tag"]
    let declined = try stack.run(command)
    #expect(declined.code == 130 && declined.log.contains("services.base.labels.ci.token"))
    #expect(!declined.log.contains("fixture-grandparent-value"))
    let approved = try stack.run(command + ["--yes"])
    #expect(approved.code == 0 && approved.log.contains("3 source layers"))
  }

  @Test func publicationPreservesVariablesInTypedFields() async throws {
    let stack = try Publication()
    defer { stack.remove() }
    let yaml = """
      services:
        web:
          image: alpine
          ports:
            - "${DASHBOARD_PORT:-3000}:3000"
            - "${BIND_IP:-127.0.0.1}:${METRICS_PORT:-9090}:9090/tcp"
          mem_limit: ${MEM_LIMIT:-1g}
          pids_limit: ${PIDS_LIMIT:-256}
          stop_grace_period: ${GRACE_PERIOD:-5s}
          deploy:
            replicas: ${REPLICAS:-2}
          healthcheck:
            test: ["CMD", "true"]
            retries: ${RETRIES:-3}
      """
    try stack.write(yaml)
    let sources = PublishSources(withEnvironment: false)
    let project = try await ProjectLoader(
      options: Options(command: "publish"), environment: ["DASHBOARD_PORT": "4321"],
      directory: stack.directory
    ).load(publication: sources)
    let layers = try sources.layers(for: project, confirmed: true)
    #expect(layers.count == 1)
    let layer = try #require(layers.first)
    let staged = try ComposeYAML.parse(String(decoding: layer.bytes, as: UTF8.self))
    #expect(staged == (try ComposeYAML.parse(yaml)))
  }

  @Test func publicationInterpolatesWhetherAnEnvironmentFileIsRequired() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write(
      """
      services:
        app:
          image: alpine
          env_file:
            - path: optional.env
              required: "${PUBLISH_REQUIRE_ENV:-false}"
      """)
    let command = ["publish", "--dry-run", "--yes", "--with-env", "127.0.0.1:1/project:tag"]
    let optional = try stack.run(command)
    #expect(optional.code == 0 && optional.log.contains("1 source layers"))
    let missing = try stack.run(command, environment: ["PUBLISH_REQUIRE_ENV": "true"])
    #expect(missing.code == 1 && missing.log.contains("file not found in services.app.env_file"))
    try stack.write("MODE=fixture\n", file: "optional.env")
    let required = try stack.run(command, environment: ["PUBLISH_REQUIRE_ENV": "true"])
    #expect(required.code == 0 && required.log.contains("2 source layers"))
  }

  @Test(arguments: [false, true])
  func publicationHonorsAnExplicitlyEmptyIncludeEnvironment(withOtherFile: Bool) throws {
    let stack = try Publication()
    defer { stack.remove() }
    let files = withOtherFile ? "[/dev/null, selected.env]" : "'${EMPTY_ENV}'"
    try stack.write(
      """
      include: [{path: child/compose.yaml, env_file: \(files)}]
      services: {app: {image: scratch}}
      """)
    try stack.write("SOURCE=never-publish.yaml\n", file: "child/.env")
    try stack.write("SOURCE=selected.yaml\n", file: "selected.env")
    try stack.write("include: ['nested/${SOURCE:-empty.yaml}']", file: "child/compose.yaml")
    let selected = withOtherFile ? "selected" : "empty"
    try stack.write("services: {worker: {image: scratch}}", file: "child/nested/\(selected).yaml")
    for withEnvironment in [false, true] {
      let command = ["publish", "--dry-run", "--yes", "127.0.0.1:1/nested:test"]
      let result = try stack.run(
        command + (withEnvironment ? ["--with-env"] : []), environment: ["EMPTY_ENV": "/dev/null"])
      let layers = withOtherFile && withEnvironment ? 4 : 3
      #expect(
        result.code == 0 && result.log.contains("\(layers) source layers"),
        Comment(rawValue: result.log))
      #expect(!result.log.contains("never-publish"))
    }
  }

  @Test func publicationStagesNestedIncludesInTheirInterpolationScope() throws {
    let stack = try Publication()
    defer { stack.remove() }
    try stack.write(
      """
      include:
        - path: [definitions/base.yaml, definitions/override.yaml]
          project_directory: scope
          env_file: local.env
      services: {app: {image: alpine}}
      """)
    try stack.write("INCLUDE_NAME=nested.yaml\nSECRET=private-file-value", file: "local.env")
    try stack.write(
      """
      include: ["${INCLUDE_NAME:?missing include scope}"]
      services:
        db:
          extends: {file: db-parent.yaml, service: parent}
          env_file:
            - path: optional.env
              required: false
      """, file: "definitions/base.yaml")
    try stack.write(
      "services: {db: {labels: {mode: override}}}",
      file: "definitions/override.yaml")
    try stack.write(
      "services: {sidecar: {image: alpine, label_file: metadata.labels}}",
      file: "scope/nested.yaml")
    try stack.write("services: {parent: {image: alpine}}", file: "scope/db-parent.yaml")
    try stack.write("mode=label-only-value", file: "scope/metadata.labels")
    try stack.write("IMPLICIT=secret-default", file: "scope/.env")

    let command = ["publish", "--dry-run", "127.0.0.1:1/never/contact"]
    let declined = try stack.run(command)
    #expect(declined.code == 130, "\(declined.log)")
    #expect(declined.log.contains("label_file") && declined.log.contains("include.env_file"))
    let omitted = try stack.run(command + ["--yes"])
    #expect(omitted.code == 0 && omitted.log.contains("6 source layers"))
    let full = try stack.run(command + ["--yes", "--with-env"])
    #expect(full.code == 0 && full.log.contains("8 source layers"))
    for result in [declined, omitted, full] {
      for value in ["label-only-value", "private-file-value", "secret-default", "metadata.labels"] {
        #expect(!result.log.contains(value))
      }
    }
  }

  @Test func publicationRejectsDependenciesOutsideProjectWithoutPrintingTheirPaths() throws {
    let stack = try Publication()
    defer { stack.remove() }
    let outside = try Publication()
    defer { outside.remove() }
    try outside.write("services: {sidecar: {image: alpine}}", file: "private.yaml")
    try outside.write("PASSWORD=private-value", file: "private.env")
    try FileManager.default.createSymbolicLink(
      at: stack.directory.appendingPathComponent("unsafe"),
      withDestinationURL: outside.directory)
    for (declaration, field) in [
      ("include: [unsafe/private.yaml]", "include.path"),
      ("include: [{path: child.yaml, project_directory: unsafe}]", "include.project_directory"),
      ("include: [{path: child.yaml, env_file: unsafe/private.env}]", "include.env_file"),
      ("services: {app: {image: alpine, label_file: unsafe/private.env}}", "label_file"),
      ("services: {app: {image: alpine, env_file: unsafe/private.env}}", "env_file"),
    ] {
      try stack.write("services: {sidecar: {image: alpine}}", file: "child.yaml")
      try stack.write(declaration)
      let result = try stack.run(["publish", "-y", "--with-env", "127.0.0.1:1/never/contact"])
      #expect(result.code == 1 && result.log.contains(field))
      #expect(result.log.contains("inside the publish project directory"))
      #expect(!result.log.contains("private.yaml") && !result.log.contains("private.env"))
      #expect(!result.log.contains(outside.directory.path) && !result.log.contains("private-value"))
    }
  }

}

private struct Publication {
  let directory: URL
  init() throws { directory = try envFixtureDirectory() }
  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ yaml: String, file: String = "compose.yaml") throws {
    let location = directory.appendingPathComponent(file)
    try FileManager.default.createDirectory(
      at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
    try yaml.write(to: location, atomically: true, encoding: .utf8)
  }

  func run(
    _ arguments: [String], input: String? = nil, environment: [String: String] = [:],
    registry: PublicationRegistry? = nil
  ) throws -> (code: Int32, log: String) {
    let process = Process()
    process.executableURL = try composeExecutable()
    process.currentDirectoryURL = directory
    process.environment = ["PATH": "/usr/bin:/bin", "PUBLISH_TEST_SECRET": "host-only-value"]
      .merging(environment) { _, value in value }
    process.arguments = ["-p", "verify"] + arguments
    let stdin: FileHandle
    if let input {
      let path = directory.appendingPathComponent("publication.stdin")
      try Data(input.utf8).write(to: path)
      stdin = try FileHandle(forReadingFrom: path)
      try FileManager.default.removeItem(at: path)
    } else {
      stdin = .nullDevice
    }
    var output = Data()
    let result = try SupervisedCommand.capture(
      process, timeout: 30, discardOutput: true, input: stdin,
      receive: { data, _ in output.append(data) })
    let log = String(decoding: output, as: UTF8.self)
    guard let result else {
      let requests = registry?.requests.withLock { $0 } ?? []
      throw ComposeError("compose \(arguments) timed out. Registry requests: \(requests)\n\(log)")
    }
    return (result.status, log)
  }
}

private final class PublicationRegistry: Sendable {
  private let listener: NWListener
  var port: UInt16? { listener.port?.rawValue }
  let requests = Mutex<[String]>([])

  init() throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
    let queue = DispatchQueue(label: "compose.publish-registry-test")
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
      switch state {
      case .ready, .failed, .cancelled: ready.signal()
      default: break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else {
        connection.cancel()
        return
      }
      connection.start(queue: queue)
      self.receive(connection)
    }
    listener.start(queue: queue)
    do {
      try #require(ready.wait(timeout: .now() + .seconds(5)) == .success)
      try #require(port != nil)
    } catch {
      listener.cancel()
      throw error
    }
  }

  func close() { listener.cancel() }

  private func receive(_ connection: NWConnection, buffer: Data = Data()) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, end, error in
      let request = buffer + (data ?? Data())
      if let boundary = request.range(of: Data("\r\n\r\n".utf8)) {
        let header = String(decoding: request[..<boundary.lowerBound], as: UTF8.self)
        let lines = header.components(separatedBy: "\r\n")
        let size =
          lines.compactMap { line -> Int? in
            let prefix = "Content-Length:"
            guard line.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
            return Int(line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
          }.first ?? 0
        if size >= 0, request.count - boundary.upperBound >= size,
          let line = lines.first, let version = line.lastIndex(of: " ")
        {
          let body = request[boundary.upperBound..<(boundary.upperBound + size)]
          self.respond(to: String(line[..<version]), body: body, over: connection)
          return
        }
      }
      if end || error != nil || request.count > 65536 {
        connection.cancel()
      } else {
        self.receive(connection, buffer: request)
      }
    }
  }

  private func respond(to request: String, body: Data, over connection: NWConnection) {
    requests.withLock { $0.append(request) }
    let status: String
    var headers = ""
    if request.contains("/denied/") {
      status = "403 Forbidden"
    } else if request.hasPrefix("PUT ") && request.contains("/manifests/") {
      status = "201 Created"
      let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
      headers = "Docker-Content-Digest: sha256:\(digest)\r\nLocation: \(request.dropFirst(4))\r\n"
    } else if request.hasPrefix("HEAD ") && request.contains("/manifests/") {
      status = "404 Not Found"
    } else {
      status = "200 OK"
    }
    let response =
      "HTTP/1.1 \(status)\r\n\(headers)Content-Length: 0\r\nConnection: close\r\n\r\n"
    connection.send(
      content: Data(response.utf8),
      completion: .contentProcessed { _ in
        connection.cancel()
      })
  }
}
