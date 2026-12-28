import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct ImageCommandTests {
  @Test func deprecatedPushFlagContinuesAfterFailedAndMissingImages() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            build:
              context: .
              tags: [missing:1]
        """)
    defer { fixture.remove() }
    let normal = try fixture.run(["push"], environment: ["TEST_STORE_EXIT": "47"])
    #expect(normal.status == 1 && normal.output.contains("missing:1"))
    let failure = try fixture.run(
      ["push", "--ignore-missing"], environment: ["TEST_STORE_EXIT": "47"])
    #expect(failure.status == 47)
    let ignored = try fixture.run(
      ["push", "--ignore-push-failures"], environment: ["TEST_STORE_EXIT": "47"])
    #expect(ignored.status == 0)
    #expect(ignored.output.contains("--ignore-push-failures is deprecated"))
    #expect(ignored.output.contains("pushing present:1 failed"))
    #expect(ignored.output.contains("missing:1"))
    let json = try fixture.run(
      ["--progress=json", "push", "--ignore-push-failures"],
      environment: ["TEST_STORE_EXIT": "47"])
    try #require(json.status == 0, Comment(rawValue: json.output))
    let events = try json.output.split(whereSeparator: \.isNewline).map {
      try Value.parseJSON(String($0))
    }
    #expect(
      events.filter { $0["id"] == "present:1" }.map { $0["status"] } == ["Working", "Warning"])
    #expect(events.filter { $0["id"] == "missing:1" }.map { $0["status"] } == ["Warning"])
    let conflicting = try fixture.run(["push", "--ignore-push-failures=false", "--ignore-missing"])
    #expect(conflicting.status == 1 && conflicting.calls.isEmpty)
  }

  @Test func globalInsecureRegistryDoesNotChangeServicePulls() throws {
    let host = "registry.test:5000"
    let image = "\(host)/app:1"
    let fixture = try ImageFixture(
      configuration: "services: {app: {image: '\(image)', build: .}}")
    defer { fixture.remove() }

    let result = try fixture.run(["--insecure-registry", host, "pull", "--quiet"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.contains(["image", "pull", "--progress", "none", image]))
  }

  @Test func pushPlansOneTransferPerStoredTagAcrossPlatformSelections() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          arm: {image: 'present:1', platform: linux/arm64, build: .}
          explicit: {image: 'present:1', build: {platforms: [linux/arm64]}}
          unavailable: {image: 'present:1', platform: linux/amd64, build: .}
          alias: {image: 'docker.io/library/present:1', platform: linux/amd64, build: .}
          multi:
            image: 'present:1'
            platform: linux/arm64
            build: {context: ., platforms: [linux/arm64, linux/amd64]}
        """)
    defer { fixture.remove() }
    let single = try fixture.run(["--dry-run", "push", "arm"])
    #expect(single.status == 0)
    #expect(single.output.contains("container image push present:1"))
    let explicit = try fixture.run(["--dry-run", "push", "explicit"])
    #expect(explicit.status == 0 && explicit.calls == single.calls)
    let unavailable = try fixture.run(["--dry-run", "push", "unavailable"])
    #expect(unavailable.status == 0 && unavailable.calls == single.calls)
    let multi = try fixture.run(
      ["--dry-run", "push", "multi"], environment: ["CONTAINER_DEFAULT_PLATFORM": "linux/arm64"])
    #expect(multi.status == 0)
    #expect(multi.output == single.output)
    let shared = try fixture.run(
      ["--dry-run", "push", "arm", "alias", "explicit", "unavailable", "multi"],
      environment: [
        "DOCKER_DEFAULT_PLATFORM": "linux/amd64", "CONTAINER_DEFAULT_PLATFORM": "linux/amd64",
      ])
    #expect(shared.status == 0, Comment(rawValue: shared.output))
    let pushes = shared.output.split(separator: "\n").filter { $0.contains("container image push") }
    #expect(pushes.count == 1)
    #expect(!shared.output.contains("--platform"))
  }

  @Test func pushUsesTheAppleDefaultBeforeDeduplicatingDestinations() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present
            build:
              context: .
              tags: [ghcr.io/present:latest, docker.io/library/present:latest, registry-1.docker.io/present]
        """)
    defer { fixture.remove() }
    try fixture.storeImages([
      ("ghcr.io/present:latest", "1"),
      ("docker.io/library/present:latest", "2"),
      ("registry-1.docker.io/library/present:latest", "3"),
    ])

    let result = try fixture.run(["--dry-run", "push"], environment: ["TEST_REGISTRY": "ghcr.io"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let pushes = result.output.split(whereSeparator: \.isNewline)
      .filter { $0.contains("container image push") }
    #expect(pushes.count == 2)
    #expect(pushes.contains { $0.hasSuffix(" push present") })
    #expect(pushes.contains { $0.hasSuffix("docker.io/library/present:latest") })
  }

  @Test func pushIgnoreMissingRetainsAStoredAliasOfTheSameDestination() throws {
    let missing = "docker.io/library/present:1"
    let present = "registry-1.docker.io/library/present:1"
    let fixture = try ImageFixture(
      configuration: "services: {app: {image: '\(missing)', build: {tags: ['\(present)']}}}")
    defer { fixture.remove() }
    try fixture.storeImages([(present, "1")])

    let result = try fixture.run(["--dry-run", "push", "--ignore-missing"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.output.contains("No local image"))
    #expect(result.output.contains("container image push \(present)"))
    #expect(!result.output.contains("container image push \(missing)"))
  }

  @Test(arguments: [
    ("registry.example/team/app:release", "registry.example/team/app:release", "docker.io"),
    ("app", "docker.io/library/app:latest", "docker.io"),
    ("app", "registry.example/app:latest", "registry.example"),
    ("app:release", "app:release", "docker.io"),
  ])
  func pushIgnoreMissingFailsWhenTheRequestedTagHasAnUnreadableRoot(
    names: (requested: String, stored: String, registry: String)
  ) throws {
    let fixture = try ImageFixture(
      configuration: "services: {app: {image: '\(names.requested)', build: .}}")
    defer { fixture.remove() }
    try fixture.storeImages([], unreadable: [names.stored])

    let run = try fixture.run(
      ["push", "--ignore-missing"], environment: ["TEST_REGISTRY": names.registry])
    #expect(run.status == 1)
    #expect(run.output.contains("cannot read local image descriptor for \(names.requested)"))
    #expect(!run.output.contains("No local image"))
  }

  @Test func pushIgnoreMissingRequiresAReadableConsistentInventory() throws {
    let fixture = try ImageFixture(
      configuration: "services: {app: {image: 'missing:1', build: .}}")
    defer { fixture.remove() }
    try fixture.storeImages([])

    let failed = try fixture.run(
      ["push", "--ignore-missing"], environment: ["TEST_STORE_EXIT": "47"])
    #expect(failed.status == 47)
    #expect(!failed.output.contains("No local image"))

    try fixture.write("state.json", "[]")
    let invalid = try fixture.run(["push", "--ignore-missing"])
    #expect(invalid.status == 1 && invalid.output.contains("local image inventory"))
    #expect(!invalid.output.contains("No local image"))

    try fixture.storeImages([("docker.io/library/present:1", "1")])
    try fixture.write("state.json", "{}")
    let inconsistent = try fixture.run(["push", "--ignore-missing"])
    #expect(inconsistent.status == 1 && inconsistent.output.contains("local image inventory"))
    #expect(!inconsistent.output.contains("No local image"))

    try fixture.storeImages([])
    let missing = try fixture.run(["push", "--ignore-missing"])
    #expect(missing.status == 0 && missing.output.contains("No local image"))

    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("state.json"))
    let fresh = try fixture.run(["push", "--ignore-missing"])
    #expect(fresh.status == 0 && fresh.output.contains("No local image"))
  }

  @Test func pushRequiresTheRequestedLocalTagEvenWhenAnAnnotationMatches() throws {
    let requested = "registry.example/team/app:release"
    let backup = "registry.example/team/app:backup"
    let fixture = try ImageFixture(
      configuration: "services: {app: {image: '\(requested)', build: .}}")
    defer { fixture.remove() }
    try fixture.storeImages([(backup, "1")], annotation: requested)

    let missing = try fixture.run(["--dry-run", "push", "--ignore-missing"])
    try #require(missing.status == 0, Comment(rawValue: missing.output))
    #expect(missing.output.contains("No local image"))
    #expect(!missing.output.contains("container image push"))

    try fixture.storeImages([(backup, "1"), (requested, "2")], annotation: requested)
    let exact = try fixture.run(["--dry-run", "push"])
    try #require(exact.status == 0, Comment(rawValue: exact.output))
    #expect(exact.output.contains("container image push \(requested)"))
    #expect(!exact.output.contains(backup))

    let digest = String(repeating: "2", count: 64)
    try fixture.write("content/blobs/sha256/\(digest)", "wrong size")
    let blocked = try fixture.run(
      ["push"],
      environment: [
        "CONTAINER_REGISTRY_HOST": "registry.example", "CONTAINER_REGISTRY_USER": "fixture",
        "CONTAINER_REGISTRY_TOKEN": "fixture",
      ])
    #expect(blocked.status != 0)
    #expect(blocked.output.contains("invalid image content for sha256:\(digest)"))
  }

  @Test func pushRefusesUnreadableContentWithoutUsingTheImageExporter() throws {
    let fixture = try ImageFixture(configuration: "services: {app: {image: 'present:1', build: .}}")
    defer { fixture.remove() }
    let result = try fixture.run(["push"])
    #expect(result.status != 0 && result.output.contains("image content"))
    #expect(!result.calls.contains { $0.starts(with: ["image", "save"]) })
  }

  @Test func configListsDependencyOrderJobsAndInitImagesButSkipsPureProviders() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: primary
            depends_on: [db]
            pre_start:
              - {image: helper, command: [setup]}
              - {image: primary, command: [migrate]}
          db: {image: database}
          store: {provider: {type: external}}
          builder: {build: .}
        jobs:
          backup: {image: database, triggers: {manual: true}}
        """)
    defer { fixture.remove() }
    let services = try fixture.run(["config", "--services"])
    try #require(services.status == 0, Comment(rawValue: services.output))
    #expect(services.output.split(separator: "\n") == ["db", "app", "builder", "store"])
    let images = try fixture.run(["config", "--images"])
    try #require(images.status == 0, Comment(rawValue: images.output))
    #expect(
      images.output.split(separator: "\n").sorted() == [
        "database", "database", "helper", "primary", "project-builder",
      ])
    #expect(images.calls.isEmpty)
  }

  @Test func configListsImageMountsForSelectedServicesAndJobs() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: example/main
            pre_start:
              - image: example/helper
                command: [setup]
                volumes: [{type: image, source: example/step-only, target: /tool}]
            volumes:
              - {type: image, source: example/main, target: /self}
              - {type: image, source: example/data, target: /data}
              - {type: image, source: example/data, target: /other}
          unrelated: {image: example/other}
        jobs:
          backup:
            image: example/job
            triggers: {manual: true}
            volumes:
              - {type: image, source: example/assets, target: /files}
              - {type: image, source: example/job, target: /self}
        """)
    defer { fixture.remove() }
    let images = try fixture.run(["config", "--images", "app"])
    try #require(images.status == 0, Comment(rawValue: images.output))
    #expect(
      images.output.split(separator: "\n") == [
        "example/main", "example/helper", "example/data", "example/data", "example/job",
        "example/assets",
      ])
    #expect(images.calls.isEmpty)
  }

  @Test func configReusesPinnedImagesOfflineAndBuildsAMergeableLockOverride() throws {
    let digest = "sha256:" + String(repeating: "1", count: 64)
    let other = "sha256:" + String(repeating: "2", count: 64)
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1@\(digest)
            pre_start: [{image: "registry.test:5000/tools/init:edge@\(other)", command: [setup]}]
            volumes:
              - {type: image, source: "busybox@\(other)", target: /assets}
              - "data:/data"
          local: {build: .}
        jobs:
          backup: {image: "present:1@\(digest)", triggers: {manual: true}}
        volumes:
          data: {}
        """)
    defer { fixture.remove() }
    let flags = ["config", "--format=json"]
    let full = try fixture.run(flags + ["--resolve-image-digests"])
    try #require(full.status == 0, Comment(rawValue: full.output))
    let rendered = try Value.parseJSON(full.output)
    let app = rendered["services"]["app"]
    #expect(app["image"].string == "docker.io/library/present@\(digest)")
    #expect(rendered["jobs"]["backup"]["image"] == app["image"])
    #expect(
      app["pre_start"].array.first?["image"].string == "registry.test:5000/tools/init@\(other)")
    #expect(app["volumes"].array.first?["source"].string == "docker.io/library/busybox@\(other)")
    #expect(full.calls.isEmpty)
    let lock = try fixture.run(flags + ["--lock-image-digests", "-o", "lock.json"])
    try #require(lock.status == 0, Comment(rawValue: lock.output))
    #expect(lock.output.contains("pre_start"))
    let file = fixture.directory.appendingPathComponent("lock.json")
    let override = try Value.parseJSON(String(contentsOf: file, encoding: .utf8))
    #expect(override["name"] == "")
    #expect(override["services"]["app"]["pre_start"].isNull)
    #expect(override["services"]["app"]["volumes"].array.count == 1)
    #expect(override["services"]["local"] == ["command": .null, "entrypoint": .null])
    #expect(override["jobs"]["backup"]["image"] == app["image"])
    #expect(override["volumes"].isNull)
  }

  @Test func printAndNativeBuildRespectTheBuilderBoundary() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {build: {dockerfile_inline: "FROM scratch"}}
        """)
    defer { fixture.remove() }
    let flags = ["--builder", "remote", "--provenance=mode=max", "--sbom=true"]
    let plan = try fixture.run(["build", "--print"] + flags)
    try #require(plan.status == 0, Comment(rawValue: plan.output))
    #expect(try Value.parseJSON(plan.output)["target"]["app"]["attest"].isNull)
    #expect(plan.calls.isEmpty)
    for flag in ["--provenance=true", "--sbom=generator=test"] {
      let failed = try fixture.run(["build", flag])
      #expect(failed.status != 0 && failed.calls.isEmpty)
      #expect(failed.output.contains("Apple container build"))
    }
    let native = try fixture.run([
      "build", "--builder=default", "--provenance=false", "--sbom=false",
    ])
    #expect(native.status == 0, Comment(rawValue: native.output))
    #expect(native.calls.map(\.first) == ["build"])
  }

  @Test func nativeBuildHonorsAttestationDisablesOverComposeSettings() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM scratch"
              provenance: mode=max
              sbom: true
        """)
    defer { fixture.remove() }

    for flags in [[], ["--provenance=false"], ["--provenance=", "--sbom=false"]] {
      let failed = try fixture.run(["build"] + flags)
      #expect(failed.status != 0 && failed.calls.isEmpty)
      #expect(failed.output.contains(flags == ["--provenance=false"] ? "sbom" : "provenance"))
    }
    for flags in [
      ["--provenance=false", "--sbom=false"],
      ["--provenance=0", "--sbom=F"],
      ["--provenance=disabled=true", "--sbom=false"],
    ] {
      let result = try fixture.run(["build"] + flags)
      try #require(result.status == 0, Comment(rawValue: result.output))
      #expect(result.calls.map(\.first) == ["build"])
    }

    let plan = try fixture.run(["build", "--print", "--provenance=false", "--sbom=false"])
    try #require(plan.status == 0, Comment(rawValue: plan.output))
    let target = try Value.parseJSON(plan.output)["target"]["app"]
    #expect(target["attest"] == ["type=provenance,mode=max", "type=sbom"])
    #expect(plan.calls.isEmpty)
  }

  @Test func nativeBuildSSHOverridesOnlyTheMatchingIdentity() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          named:
            build:
              dockerfile_inline: "FROM scratch"
              ssh: [signing=./key]
          same:
            build:
              dockerfile_inline: "FROM scratch"
              ssh: [default=./key]
        """)
    defer { fixture.remove() }
    let environment = ["SSH_AUTH_SOCK": fixture.directory.appendingPathComponent("agent").path]
    let named = try fixture.run(["build", "--ssh=default", "named"], environment: environment)
    #expect(named.status != 0 && named.calls.isEmpty)
    #expect(named.output.contains("requires container build --ssh default"))

    let same = try fixture.run(["build", "--ssh=default", "same"], environment: environment)
    try #require(same.status == 0, Comment(rawValue: same.output))
    let command = try #require(same.calls.first)
    let identities = zip(command, command.dropFirst()).compactMap { $0 == "--ssh" ? $1 : nil }
    #expect(identities == ["default"])
  }

  @Test func nativeBuildAcceptsAppleMemorySizeSyntax() throws {
    let fixture = try ImageFixture(
      configuration: "services: {app: {build: {dockerfile_inline: FROM scratch}}}")
    defer { fixture.remove() }
    for size in ["512MiB", ".5GiB", " .5 GiB ", "512. MiB"] {
      let result = try fixture.run(["build", "--memory=\(size)"])
      try #require(result.status == 0, Comment(rawValue: result.output))
      let command = try #require(result.calls.first)
      let sizes = zip(command, command.dropFirst()).compactMap { $0 == "--memory" ? $1 : nil }
      #expect(sizes == [size])
    }
    for size in ["bad", "512mi", "-512m"] {
      let failed = try fixture.run(["build", "--memory=\(size)"])
      #expect(failed.status != 0 && failed.calls.isEmpty)
      #expect(failed.output.contains("invalid build memory limit"))
    }
  }

  @Test func buildSelectsNamedBuilderFromEnvironmentUnlessOverridden() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {build: {dockerfile_inline: "FROM scratch"}}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let environment = ["BUILDX_BUILDER": "remote"]
    let namedSelections: [(flags: [String], builder: String)] = [
      ([], "remote"), (["--builder="], "remote"), (["--builder=explicit"], "explicit"),
    ]
    for selection in namedSelections {
      let checked = try fixture.run(
        ["build", "--check", "app"] + selection.flags, environment: environment)
      try #require(checked.status == 0, Comment(rawValue: checked.output))
      #expect(checked.calls.count == 1)
      #expect(
        checked.calls.first?.prefix(5) == [
          "docker", "buildx", "bake", "--builder", selection.builder,
        ]
      )
    }

    let native = try fixture.run(["build", "app"])
    #expect(native.status == 0, Comment(rawValue: native.output))
    #expect(native.calls.map(\.first) == ["build"])

    let explicitDefault = try fixture.run(
      ["build", "--builder=default", "app"], environment: environment)
    #expect(explicitDefault.status == 0, Comment(rawValue: explicitDefault.output))
    #expect(explicitDefault.calls.map(\.first) == ["build"])
  }

  @Test(arguments: ["create", "run", "missing", "fallback"])
  func lifecycleNamedBuilderLoadsImagesBeforeLaunch(mode: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            pull_policy: always
            platform: linux/arm64
            build:
              dockerfile_inline: "FROM base"
              additional_contexts: {base: "service:base.lib", extra: "."}
              tags: [alias:1]
          base.lib:
            profiles: [build-only]
            build: {dockerfile_inline: "FROM scratch"}
          unrelated:
            build: {dockerfile_inline: "FROM scratch"}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let arguments: [String]
    switch mode {
    case "create": arguments = ["create", "--build", "app"]
    case "run": arguments = ["run", "--rm", "-T", "--no-deps", "--build", "app", "true"]
    case "missing": arguments = ["up", "--no-start", "--pull", "never", "--quiet-build", "app"]
    default: arguments = ["run", "--rm", "-T", "--no-deps", "app", "true"]
    }
    let result = try fixture.run(
      ["--parallel", "1"] + arguments,
      environment: ["BUILDX_BUILDER": "remote", "TEST_BAKE_LOAD_DENIED": "1"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let bake = try #require(
      result.calls.firstIndex { $0.starts(with: ["docker", "buildx", "bake"]) })
    #expect(result.calls[bake].prefix(5) == ["docker", "buildx", "bake", "--builder", "remote"])
    #expect(result.calls.filter { $0.first == "docker" }.count == 1)
    if mode == "missing" {
      let progress = try #require(result.calls[bake].firstIndex(of: "--progress"))
      #expect(result.calls[bake].dropFirst(progress + 1).first == "quiet")
    }
    #expect(!result.calls.contains { $0.first == "build" })
    let pulls = result.calls[..<bake].filter { $0.starts(with: ["image", "pull"]) }
    #expect(
      pulls
        == (mode == "fallback" ? [["image", "pull", "--platform", "linux/arm64", "denied:1"]] : []))
    let launch = try #require(
      result.calls.firstIndex { ["create", "run"].contains($0.first ?? "") })
    let beforeLaunch = result.calls[..<launch]
    #expect(beforeLaunch.filter { $0.starts(with: ["image", "load", "--input"]) }.count == 2)
    #expect(beforeLaunch.contains(["image", "tag", "--", "denied:1", "alias:1"]))
    #expect(result.calls[launch].contains("denied:1"))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(plan["group"]["default"]["targets"] == ["app", "base_lib"])
    #expect(plan["target"]["app"]["contexts"]["base"] == "target:base_lib")
    let context = try #require(plan["target"]["app"]["contexts"]["extra"].string)
    #expect(
      URL(fileURLWithPath: context).resolvingSymlinksInPath()
        == fixture.directory.resolvingSymlinksInPath())
    #expect(plan["target"]["app"]["platforms"] == ["linux/arm64"])
    #expect(plan["target"]["app"]["pull"].isNull)
    for target in plan["group"]["default"]["targets"].strings {
      let archive = try #require(plan["target"][target]["output"].array.first?["dest"].string)
      #expect(!FileManager.default.fileExists(atPath: archive))
    }
  }

  @Test func lifecycleNamedBuilderUsesOnlyShellSelectionAndSkipsUnneededBuilds() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            pull_policy: never
            build:
              dockerfile_inline: "FROM scratch"
              additional_contexts: {extra: "."}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    try fixture.write(".env", "BUILDX_BUILDER=dotenv-builder\n")
    let forced = ["--dry-run", "up", "-d", "--build", "app"]
    for environment in [[:], ["BUILDX_BUILDER": "default"]] {
      let native = try fixture.run(forced, environment: environment)
      #expect(native.status != 0 && native.output.contains("build.additional_contexts"))
      #expect(!native.calls.contains { $0.first == "docker" })
    }

    let named = ["BUILDX_BUILDER": "remote"]
    let preview = try fixture.run(forced, environment: named)
    try #require(preview.status == 0, Comment(rawValue: preview.output))
    #expect(preview.output.contains("[dry-run] docker buildx bake --builder remote build app"))
    #expect(preview.output.contains("[dry-run] container create project-app-1"))
    #expect(!preview.calls.contains { $0.first == "docker" || $0.first == "build" })

    let disabled = try fixture.run(["create", "--no-build", "app"], environment: named)
    #expect(disabled.status != 0 && disabled.output.contains("building is disabled by --no-build"))
    #expect(!disabled.calls.contains { $0.first == "docker" || $0.first == "build" })

    try fixture.write("built-denied", "")
    let reuse = try fixture.run(["create", "app"], environment: named)
    try #require(reuse.status == 0, Comment(rawValue: reuse.output))
    #expect(reuse.calls.contains { $0.first == "create" })
    #expect(!reuse.calls.contains { $0.first == "docker" || $0.first == "build" })
  }

  @Test(arguments: [["watch", "--no-up"], ["up", "--watch", "--build"]])
  func watchPreflightsRebuildsWithTheSelectedBackend(arguments: [String]) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            network_mode: none
            build:
              dockerfile_inline: FROM base
              additional_contexts: {base: 'service:base.lib'}
            develop:
              watch: [{path: src, action: rebuild}]
          base.lib:
            profiles: [toolchain]
            build: {dockerfile_inline: FROM scratch}
        """)
    defer { fixture.remove() }
    try fixture.write("src/file", "watch this")
    let command = ["--dry-run"] + arguments + ["app"]

    let named = try fixture.run(command, environment: ["BUILDX_BUILDER": "remote"])
    try #require(named.status == 0, Comment(rawValue: named.output))
    #expect(named.output.contains("[dry-run] watch app"))
    #expect(!named.calls.contains { $0.first == "docker" || $0.first == "build" })

    let native = try fixture.run(command, environment: ["BUILDX_BUILDER": "default"])
    #expect(native.status != 0 && native.output.contains("build.additional_contexts"))
  }

  @Test(arguments: ["default", "remote"])
  func lifecycleBuildUsesTheExplicitServicePlatform(builder: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            platform: linux/arm64
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/arm64, linux/amd64]
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(
      ["create", "--build", "app"],
      environment: ["BUILDX_BUILDER": builder, "TEST_BAKE_LOAD_DENIED": "1"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.contains { $0.first == "create" })
    if builder == "remote" {
      let path = fixture.directory.appendingPathComponent("bake-plan")
      let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
      #expect(plan["target"]["app"]["platforms"] == ["linux/arm64"])
      let standalone = try fixture.run(["build", "--builder=remote", "--check", "app"])
      try #require(standalone.status == 0, Comment(rawValue: standalone.output))
      let standalonePlan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
      #expect(standalonePlan["target"]["app"]["platforms"] == ["linux/arm64", "linux/amd64"])
    } else {
      let builds = result.calls.filter { $0.first == "build" }
      try #require(builds.count == 1)
      let flags = zip(builds[0], builds[0].dropFirst()).compactMap { $0 == "--platform" ? $1 : nil }
      #expect(flags == ["linux/arm64"])
    }
  }

  @Test(arguments: ["default", "remote"], ["unspecified", "single", "docker-default"])
  func lifecycleBuildDefersToTheBuilderUnlessOnePlatformIsSelected(
    builder: String, selection: String
  )
    throws
  {
    let platforms = selection == "single" ? "linux/amd64" : "linux/arm64, linux/amd64"
    let expected = selection == "unspecified" ? [] : ["linux/amd64"]
    let architecture = builder == "default" && expected.isEmpty ? "arm64" : "amd64"
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            build:
              dockerfile_inline: FROM scratch
              platforms: [\(platforms)]
              cache_to: [registry.test/cache:app]
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(
      ["create", "--build", "app"],
      environment: [
        "BUILDX_BUILDER": builder, "TEST_BAKE_LOAD_DENIED": "1", "TEST_BUILT_ARCH": architecture,
        "DOCKER_DEFAULT_PLATFORM": selection == "docker-default" ? "linux/amd64" : "",
      ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.contains { $0.first == "create" })
    if builder == "remote" {
      let path = fixture.directory.appendingPathComponent("bake-plan")
      let app = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))["target"]["app"]
      #expect((app.object["platforms"] == nil) == expected.isEmpty)
      #expect(app["platforms"].strings == expected)
      #expect(app["cache-to"].strings == ["registry.test/cache:app"])
    } else {
      let builds = result.calls.filter { $0.first == "build" }
      try #require(builds.count == 1)
      let flags = zip(builds[0], builds[0].dropFirst())
      #expect(flags.compactMap { $0 == "--platform" ? $1 : nil } == expected)
      #expect(
        flags.compactMap { $0 == "--cache-out" ? $1 : nil } == [
          "type=registry,ref=registry.test/cache:app"
        ])
    }
  }

  @Test(arguments: ["default", "remote"], ["consumer", "hook"])
  func lifecycleBuildKeepsThePlatformRequiredByASelectedConsumer(builder: String, consumer: String)
    throws
  {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            pull_policy: build
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/amd64, linux/s390x]
          consumer:
            image: denied:1
            network_mode: none
            pull_policy: never
            platform: linux/amd64
          hook:
            image: present:1
            network_mode: none
            pull_policy: never
            pre_start: [{image: 'denied:1', platform: linux/amd64, command: [prepare]}]
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(
      ["create", "app", consumer],
      environment: [
        "BUILDX_BUILDER": builder, "TEST_BAKE_LOAD_DENIED": "1", "TEST_BUILT_ARCH": "amd64",
      ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.filter { $0.first == "create" }.count == 2)
    #expect(!result.calls.contains { $0.starts(with: ["image", "pull"]) })
    if builder == "remote" {
      let path = fixture.directory.appendingPathComponent("bake-plan")
      let app = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))["target"]["app"]
      #expect(app["platforms"] == ["linux/amd64"])
    } else {
      let builds = result.calls.filter { $0.first == "build" }
      try #require(builds.count == 1)
      #expect(
        zip(builds[0], builds[0].dropFirst()).compactMap { $0 == "--platform" ? $1 : nil }
          == ["linux/amd64"])
    }
  }

  @Test(arguments: ["amd64", "arm64"])
  func lifecycleBuildChecksTheRemoteDefaultAfterLoadingOverACachedTag(architecture: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            pull_policy: build
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/ppc64le, linux/s390x]
          consumer:
            image: denied:1
            network_mode: none
            pull_policy: always
            platform: linux/amd64
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(
      ["--parallel", "1", "create", "app", "consumer"],
      environment: [
        "BUILDX_BUILDER": "remote", "TEST_BAKE_LOAD_DENIED": "1", "TEST_BUILT_ARCH": architecture,
        "TEST_CACHED_ARCH": "arm64",
      ])
    #expect(result.status == (architecture == "amd64" ? 0 : 47), Comment(rawValue: result.output))
    let load = try #require(result.calls.firstIndex { $0.starts(with: ["image", "load"]) })
    let inspect = ["image", "inspect", "denied:1"]
    #expect(result.calls[..<load].contains(inspect))
    #expect(result.calls[load...].contains(inspect))
    #expect(result.calls.filter { $0.first == "create" }.count == (architecture == "amd64" ? 2 : 0))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let app = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))["target"]["app"]
    #expect(app.object["platforms"] == nil)
  }

  @Test func lifecycleNamedBuilderDistributesTheBuiltProviderPlatform() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            build:
              dockerfile_inline: "FROM scratch"
              additional_contexts: {extra: "."}
            provider: {type: fixture}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    try fixture.install(
      "provider",
      #"""
      #!/bin/sh
      if [ "$2" = metadata ]; then
        printf '%s\n' '{"pull":{}}'
        exit 0
      fi
      printf 'provider' >> "$COMPOSE_TEST_LOG"
      for arg in "$@"; do printf '\t%s' "$arg" >> "$COMPOSE_TEST_LOG"; done
      printf '\n' >> "$COMPOSE_TEST_LOG"
      """#)
    let provider = fixture.directory.appendingPathComponent("provider").path
    let selection = try JSONEncoder().encode(["fixture": provider])
    let result = try fixture.run(
      ["--parallel", "1", "create", "app"],
      environment: [
        "BUILDX_BUILDER": "remote",
        "TEST_BAKE_LOAD_DENIED": "1",
        "DOCKER_DEFAULT_PLATFORM": "linux/arm64",
        "CONTAINER_DEFAULT_PLATFORM": "linux/amd64",
        "COMPOSE_PROVIDER_EXECUTABLES": String(decoding: selection, as: UTF8.self),
      ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let distribution = try #require(
      result.calls.firstIndex { $0.first == "provider" && $0.contains("pull") })
    #expect(result.calls[distribution].contains("--image=denied:1"))
    #expect(result.calls[distribution].contains("--source=local"))
    #expect(
      result.calls[distribution].contains("--digest=sha256:" + String(repeating: "1", count: 64)))
    #expect(result.calls[..<distribution].contains { $0.starts(with: ["image", "load"]) })
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(plan["target"]["app"]["platforms"] == ["linux/arm64"])
  }

  @Test func explicitBuildxBuilderExportsLoadsAndTagsImages() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          base.lib:
            build: {dockerfile_inline: "FROM scratch"}
          app:
            image: example/app:v1
            platform: linux/arm64
            build:
              context: https://example.test/repo.git
              dockerfile: src/Buildfile
              additional_contexts:
                base: "service:base.lib"
                data: "./assets"
              no_cache_filter: [compile]
              cache_from: ["type=registry,ref=example/cache"]
              extra_hosts: {site: "192.0.2.1"}
              network: none
              platforms: [linux/arm64, linux/amd64]
              tags: [example/app:extra]
              secrets: [token]
        secrets:
          token: {environment: BUILD_TOKEN}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "BUILD_TOKEN=example-test-only\n")
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run([
      "build", "--builder=remote", "--sbom=true", "--provenance=mode=max", "app",
    ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.first?.prefix(5) == ["docker", "buildx", "bake", "--builder", "remote"])
    #expect(result.calls.filter { $0.starts(with: ["image", "load", "--input"]) }.count == 2)
    let tags = result.calls.filter { $0.starts(with: ["image", "tag"]) }
    #expect(tags == [["image", "tag", "--", "example/app:v1", "example/app:extra"]])
    #expect(!result.calls.contains { $0.starts(with: ["image", "push"]) })
    let plan = try Value.parseJSON(
      String(contentsOf: fixture.directory.appendingPathComponent("bake-plan"), encoding: .utf8))
    let app = plan["target"]["app"]
    #expect(app["tags"] == ["example/app:v1"])
    #expect(app["contexts"]["base"] == "target:base_lib")
    #expect(app["contexts"]["data"].string?.hasSuffix("/assets") == true)
    #expect(app["dockerfile"] == "src/Buildfile")
    #expect(app["platforms"] == ["linux/arm64", "linux/amd64"])
    #expect(app["cache-from"] == ["type=registry,ref=example/cache"])
    #expect(app["extra-hosts"] == ["site": "192.0.2.1"])
    #expect(app["network"] == "none")
    #expect(app["no-cache-filter"] == ["compile"])
    #expect(app["attest"] == ["type=provenance,mode=max", "type=sbom"])
    #expect(app["output"].array.first?["type"] == "oci")
    #expect(!result.output.contains("example-test-only"))
    let staged = try #require(app["secret"].array.first?["src"].string)
    #expect(!FileManager.default.fileExists(atPath: staged))
  }

  @Test(arguments: ["default", "remote"])
  func buildPushFailsWhenTheBuiltTagIsAbsentDespiteAnAnnotationMatch(builder: String) throws {
    let reference = "registry.example/team/app:release"
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {image: '\(reference)', build: {dockerfile_inline: "FROM scratch"}}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    try fixture.storeImages([("registry.example/team/app:backup", "1")], annotation: reference)

    let result = try fixture.run(["build", "--builder", builder, "--push", "app"])
    #expect(result.status == 1, Comment(rawValue: result.output))
    #expect(result.output.contains("has no usable local image \(reference) to push"))
    #expect(!result.calls.contains { $0.starts(with: ["image", "push"]) })
  }

  @Test func buildxCheckDryRunAndFailuresDoNotLoadOrPushImages() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {image: 'example/app:1', build: {dockerfile_inline: 'FROM scratch'}}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let arguments = ["build", "--builder=remote", "--push", "app"]

    let dryRun = try fixture.run(["--dry-run"] + arguments)
    #expect(dryRun.status == 0 && dryRun.calls.isEmpty)
    #expect(dryRun.output.contains("[dry-run] docker buildx bake --builder remote build app"))
    #expect(dryRun.output.contains("[dry-run] container image push example/app:1"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("bake-plan").path))

    let lint = try fixture.run(arguments + ["--check"])
    #expect(lint.status == 0 && lint.calls.count == 1)
    let plan = try Value.parseJSON(
      String(contentsOf: fixture.directory.appendingPathComponent("bake-plan"), encoding: .utf8))
    #expect(plan["target"]["app"]["call"] == "lint")
    #expect(plan["target"]["app"].object["output"] == nil)

    let failed = try fixture.run(arguments, environment: ["TEST_BAKE_EXIT": "37"])
    #expect(failed.status == 37 && failed.calls.count == 1)
    let missing = try fixture.run(arguments, environment: ["TEST_BAKE_SKIP_EXPORT": "1"])
    #expect(missing.status != 0 && missing.calls.count == 1)
    #expect(missing.output.contains("did not export an OCI image"))
    let loadFailure = try fixture.run(arguments, environment: ["TEST_LOAD_EXIT": "38"])
    #expect(loadFailure.status == 38 && loadFailure.calls.count == 2)
    #expect(!loadFailure.calls.contains { $0.starts(with: ["image", "push"]) })
  }

  @Test func namedBuilderChecksTransitiveBuildContextsAcrossProfiles() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM toolchain"
              additional_contexts: {toolchain: "service:tool.chain"}
          tool.chain:
            profiles: [internal]
            image: example/toolchain:v1
            build:
              dockerfile_inline: "FROM runtime"
              additional_contexts: {runtime: "service:runtime"}
              secrets: [token]
          runtime:
            profiles: [bootstrap]
            build: {dockerfile_inline: "FROM scratch"}
          unrelated:
            profiles: [internal]
            build: {dockerfile_inline: "FROM scratch"}
        secrets:
          token: {environment: BUILD_TOKEN}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "BUILD_TOKEN=example-test-only\n")
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(["build", "--builder=remote", "--check", "app"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.count == 1)
    let plan = try Value.parseJSON(
      String(contentsOf: fixture.directory.appendingPathComponent("bake-plan"), encoding: .utf8))
    #expect(plan["group"]["default"]["targets"] == ["app", "runtime", "tool_chain"])
    #expect(plan["target"]["app"]["contexts"] == ["toolchain": "target:tool_chain"])
    #expect(plan["target"]["tool_chain"]["contexts"] == ["runtime": "target:runtime"])
    #expect(plan["target"]["tool_chain"]["tags"] == ["example/toolchain:v1"])
    #expect(plan["target"]["tool_chain"]["secret"].array.first?["id"] == "token")
    #expect(plan["target"]["unrelated"].isNull)
    for target in plan["target"].object.values {
      #expect(target["call"] == "lint")
      #expect(target["output"].isNull)
    }
  }

  @Test func namedBuilderGrantsOnlyDeclaredBuildContextPathsAndSSH() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: ssh://git@example.test/team/app.git
              additional_contexts:
                assets: "cwd://../assets"
                base: "oci-layout://../layout:v1@sha256:\(String(repeating: "1", count: 64))"
                public: "docker-image://example/base:v1"
              cache_from: ['type=local,"src=../cache,input"', 'type=registry,ref=example/cache']
              cache_to: ['dest=../cache-output,TYPE=local']
              pull: false
              provenance: mode=min
              sbom: true
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run([
      "build", "--builder=remote", "--check", "--pull", "--provenance=mode=max", "--sbom=false",
    ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let command = try #require(result.calls.first)
    let permissions = zip(command, command.dropFirst()).compactMap {
      $0 == "--allow" ? $1 : nil
    }
    let parent = fixture.directory.deletingLastPathComponent()
    #expect(permissions.contains("fs.read=" + parent.appendingPathComponent("assets").path))
    #expect(permissions.contains("fs.read=" + parent.appendingPathComponent("layout").path))
    #expect(permissions.contains("fs.read=" + parent.appendingPathComponent("cache,input").path))
    #expect(permissions.contains("fs.write=" + parent.appendingPathComponent("cache-output").path))
    #expect(permissions.contains("ssh"))
    #expect(!permissions.contains { $0.contains("example.test") || $0.contains("docker-image:") })
    let plan = try Value.parseJSON(
      String(contentsOf: fixture.directory.appendingPathComponent("bake-plan"), encoding: .utf8))
    let target = plan["target"]["app"]
    #expect(target["pull"] == true)
    #expect(target["attest"] == ["type=provenance,mode=max", "type=sbom,disabled=true"])
    #expect(target["contexts"]["base"].string?.hasPrefix("oci-layout://../layout:v1@") == true)
  }

  @Test func namedBuilderCombinesSSHIdentitiesAndGrantsAnExternalRecipeByFile() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: ./app
              dockerfile: ../../recipes/Buildfile
              ssh: ['internal=../internal-key']
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(["build", "--builder=remote", "--check", "--ssh=default"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let command = try #require(result.calls.first)
    let permissions = zip(command, command.dropFirst()).compactMap {
      $0 == "--allow" ? $1 : nil
    }
    let parent = fixture.directory.deletingLastPathComponent()
    let recipes = parent.appendingPathComponent("recipes")
    let key = parent.appendingPathComponent("internal-key")
    #expect(permissions.contains("fs.read=" + recipes.appendingPathComponent("Buildfile").path))
    #expect(!permissions.contains("fs.read=" + recipes.path))
    #expect(permissions.contains("fs.read=" + key.path))
    #expect(permissions.contains("ssh"))
    let plan = try Value.parseJSON(
      String(contentsOf: fixture.directory.appendingPathComponent("bake-plan"), encoding: .utf8))
    #expect(plan["target"]["app"]["ssh"] == [.string("internal=" + key.path), "default"])
  }

  @Test func bakePlansResolveEachSSHKeyPathAndGrantOnlyTheEffectiveIdentity() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: ./build-context
              dockerfile_inline: "FROM scratch"
              ssh:
                repo: "./first,~/second"
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)

    let local = fixture.directory
    try fixture.write("third", "third synthetic identity")
    let printed = try fixture.run(["build", "--print"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    #expect(
      try Value.parseJSON(printed.output)["target"]["app"]["ssh"]
        == [.string("repo=\(local.path)/first,\(local.path)/second")])

    let check = try fixture.run([
      "build", "--builder=remote", "--check", "--ssh=repo=./third,~/fourth",
    ])
    try #require(check.status == 0, Comment(rawValue: check.output))
    let plan = try Value.parseJSON(
      String(contentsOf: local.appendingPathComponent("bake-plan"), encoding: .utf8))
    let entries = plan["target"]["app"]["ssh"].strings
    try #require(entries.count == 1 && entries[0].hasPrefix("repo=/"))
    let paths = entries[0].dropFirst("repo=".count).split(separator: ",")
    try #require(paths.count == 2)
    let third = String(paths[0])
    #expect(try String(contentsOfFile: third, encoding: .utf8) == "third synthetic identity")
    #expect(paths[1] == local.path + "/fourth")
    let command = try #require(check.calls.first)
    #expect(command.contains("fs.read=\(third)"))
    #expect(command.contains("fs.read=\(local.path)/fourth"))
    #expect(!command.contains("fs.read=\(local.path)"))
    #expect(!command.contains("fs.read=\(local.path)/first"))
    #expect(!command.contains("fs.read=\(local.path)/second"))
    #expect(!command.contains("ssh"))
  }

  @Test func includedBuildsResolveEverySSHIdentityPathInTheIncludedProject() throws {
    let fixture = try ImageFixture(configuration: "include: [./sub/compose.yaml]")
    defer { fixture.remove() }
    try fixture.write(
      "sub/compose.yaml",
      """
      services:
        listed:
          build:
            dockerfile_inline: FROM scratch
            ssh: [default, "repo=./keys/one,./keys/two"]
        mapped:
          build:
            dockerfile_inline: FROM scratch
            ssh: {repo: "./keys/one,./keys/two"}
      """)

    let result = try fixture.run(["build", "--print"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let targets = try Value.parseJSON(result.output)["target"]
    let keys = fixture.directory.appendingPathComponent("sub/keys").path
    let identity = Value.string("repo=\(keys)/one,\(keys)/two")
    #expect(targets["listed"]["ssh"] == ["default", identity])
    #expect(targets["mapped"]["ssh"] == [identity])
  }

  @Test func namedBuilderAcceptsAttestationBooleanFlagsAndKeepsConfiguredEmptyOverrides() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM scratch"
              provenance: mode=min
              sbom: generator=example/scanner
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let planFile = fixture.directory.appendingPathComponent("bake-plan")
    let arguments = ["build", "--builder=remote", "--check"]

    let overrides = try fixture.run(arguments + ["--provenance=TRUE", "--sbom=0"])
    try #require(overrides.status == 0, Comment(rawValue: overrides.output))
    let overridden = try Value.parseJSON(String(contentsOf: planFile, encoding: .utf8))
    #expect(
      overridden["target"]["app"]["attest"] == ["type=provenance", "type=sbom,disabled=true"])

    let blank = try fixture.run(arguments + ["--provenance=", "--sbom="])
    try #require(blank.status == 0, Comment(rawValue: blank.output))
    let configured = try Value.parseJSON(String(contentsOf: planFile, encoding: .utf8))
    #expect(
      configured["target"]["app"]["attest"] == [
        "type=provenance,mode=min", "type=sbom,generator=example/scanner",
      ])
  }

  @Test func namedBuilderLimitsIndependentTargetsWhenBuildxSupportsIt() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          base:
            build: {dockerfile_inline: "FROM scratch"}
          app:
            build: {dockerfile_inline: "FROM scratch"}
          linked:
            build:
              dockerfile_inline: "FROM base"
              additional_contexts: {base: "service:base"}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let arguments = ["--parallel", "1", "build", "--builder=remote", "--check"]

    let limited = try fixture.run(arguments + ["base", "app"])
    try #require(limited.status == 0, Comment(rawValue: limited.output))
    #expect(limited.calls.first == ["docker", "buildx", "version"])
    #expect(limited.calls.last?.contains("--jobs") == true)
    #expect(limited.calls.last?.drop(while: { $0 != "--jobs" }).dropFirst().first == "1")

    let unsupported = try fixture.run(
      arguments + ["base", "app"], environment: ["TEST_BUILDX_VERSION": "v0.37.0"])
    try #require(unsupported.status == 0, Comment(rawValue: unsupported.output))
    #expect(unsupported.calls.last?.contains("--jobs") == false)
    #expect(unsupported.output.contains("requires Buildx 0.38"))

    let linked = try fixture.run(arguments + ["linked"])
    try #require(linked.status == 0, Comment(rawValue: linked.output))
    #expect(linked.calls.count == 1)
    #expect(linked.calls.first?.contains("--jobs") == false)
    #expect(linked.output.contains("cannot limit parallelism for linked build targets"))
  }

  @Test func namedBuilderStagesRemoteDockerfileOnlyDuringExecution() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: ./context
              dockerfile: https://example.test/Dockerfile
        """)
    defer { fixture.remove() }
    try fixture.install("curl", Self.fakeCurl)
    try fixture.install("docker", Self.fakeBuildx)
    let arguments = ["build", "--builder=remote", "--check", "app"]

    let dryRun = try fixture.run(["--dry-run"] + arguments)
    #expect(dryRun.status == 0 && dryRun.calls.isEmpty)
    let result = try fixture.run(arguments, environment: ["TEST_BAKE_STAGED_DOCKERFILE": "1"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.map(\.first) == ["curl", "docker"])
    #expect(result.calls.first?.last == "https://example.test/Dockerfile")
    let planPath = fixture.directory.appendingPathComponent("bake-plan")
    let plan = try Value.parseJSON(String(contentsOf: planPath, encoding: .utf8))
    let recipe = try #require(plan["target"]["app"]["dockerfile"].string)
    #expect(result.calls.first?.contains(recipe) == true)
    #expect(!FileManager.default.fileExists(atPath: recipe))
  }

  @Test func nativeBuildStagesHttpArchiveAndRemoteDockerfileOnlyDuringExecution() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: https://example.test/context.tar.gz
              dockerfile: rules/Buildfile
          separate:
            build:
              context: ./context
              dockerfile: https://example.test/Dockerfile
        """)
    defer { fixture.remove() }
    try fixture.write("context/rules/Buildfile", "FROM scratch\n")
    try fixture.write("context/payload", "for-copy")
    try fixture.archive("context")
    try fixture.install("curl", Self.fakeCurl)

    let dryRun = try fixture.run(["--dry-run", "build"])
    #expect(dryRun.status == 0 && dryRun.calls.isEmpty)
    let result = try fixture.run(["--parallel", "1", "build"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.compactMap(\.first) == ["curl", "build", "curl", "build"])
    let builds = result.calls.filter { $0.first == "build" }
    let context = try #require(builds.first?.last)
    #expect(!FileManager.default.fileExists(atPath: context))
    #expect(builds.first?.dropLast().last?.hasSuffix("/rules/Buildfile") == true)
    #expect(builds.last?.last?.hasSuffix("/context") == true)

    let failed = try fixture.run(["build", "app"], environment: ["TEST_CURL_EXIT": "22"])
    #expect(failed.status == 22 && failed.calls.compactMap(\.first) == ["curl"])
  }

  @Test func nativeGitBuildHonorsReferenceSubdirectoryAndChecksum() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: https://example.test/repo.git?branch=release&subdir=component&checksum=abcdef1
              dockerfile: custom/Recipe
        """)
    defer { fixture.remove() }
    try fixture.install("git", Self.fakeGit)

    let result = try fixture.run(["build"], environment: ["GIT_EXEC_PATH": "/unused"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(
      result.calls.contains(["git", "remote", "add", "origin", "https://example.test/repo.git"]))
    #expect(
      result.calls.contains([
        "git", "fetch", "--quiet", "--depth=1", "--", "origin", "refs/heads/release",
      ]))
    #expect(result.calls.last?.last?.hasSuffix("/component") == true)
    #expect(result.calls.last?.dropLast().last?.hasSuffix("/custom/Recipe") == true)

    let failed = try fixture.run(["build"], environment: ["TEST_GIT_CHECKSUM": "11000000000000000"])
    #expect(failed.status != 0 && failed.output.contains("checksum mismatch"))
    #expect(!failed.calls.contains { $0.first == "build" })
  }

  @Test(arguments: [
    "?branch=refs/heads/release&subdir=component",
    "?checksum=abcdef1#refs/heads/release:component",
    "?branch=release&ref=refs/heads/release&subdir=component#refs/heads/release:./component",
  ])
  func nativeGitBuildCombinesCompatibleContextSelectors(_ selectors: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: "https://example.test/repo.git\(selectors)"
              dockerfile: custom/Recipe
        """)
    defer { fixture.remove() }
    try fixture.install("git", Self.fakeGit)

    let result = try fixture.run(["build"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(
      result.calls.contains([
        "git", "fetch", "--quiet", "--depth=1", "--", "origin", "refs/heads/release",
      ]))
    #expect(result.calls.last?.first == "build")
    #expect(result.calls.last?.last?.hasSuffix("/component") == true)
    #expect(result.calls.last?.dropLast().last?.hasSuffix("/custom/Recipe") == true)
  }

  @Test(arguments: [
    "?branch=release#refs/heads/other:component",
    "?subdir=other#release:component",
    "?ref=#release:component",
    "?checksum=abcdef1#release:../private",
  ])
  func nativeGitBuildRejectsInvalidCombinedContextSelectors(_ selectors: String) throws {
    let fixture = try ImageFixture(
      configuration: "services: {app: {build: 'https://example.test/repo.git\(selectors)'}}")
    defer { fixture.remove() }
    try fixture.install("git", Self.fakeGit)

    let result = try fixture.run(["build"])
    #expect(result.status != 0)
    #expect(result.calls.isEmpty)
  }

  @Test(arguments: ["123abcd", "abcdef1", "0000000"])
  func nativeGitBuildChecksAnnotatedTagObjectOrCommit(_ checksum: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build: "https://example.test/repo.git?tag=refs/tags/v1&checksum=\(checksum)"
        """)
    defer { fixture.remove() }
    try fixture.install("git", Self.fakeGit)

    let result = try fixture.run(
      ["build"], environment: ["TEST_GIT_TAG_OBJECT": "123abcdef0123456"])
    #expect(
      result.calls.contains([
        "git", "fetch", "--quiet", "--depth=1", "--", "origin", "refs/tags/v1",
      ]))
    if checksum == "0000000" {
      #expect(result.status != 0 && result.output.contains("checksum mismatch"))
      #expect(!result.calls.contains { $0.first == "build" })
    } else {
      #expect(result.status == 0, Comment(rawValue: result.output))
      #expect(result.calls.last?.first == "build")
    }
  }

  @Test func remoteBuildRejectsTraversalAndNativeNamedContexts() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          git:
            build: {context: "https://example.test/repo.git#main:../private"}
          recipe:
            build: {context: "https://example.test/context.tar.gz", dockerfile: "../private"}
          archive:
            build: "https://example.test/context.tar.gz"
          contexts:
            build:
              dockerfile_inline: FROM scratch
              additional_contexts: {base: "docker-image://example/base"}
        """)
    defer { fixture.remove() }
    try fixture.write("context/payload", "for-copy")
    try FileManager.default.createSymbolicLink(
      atPath: fixture.directory.appendingPathComponent("context/Dockerfile").path,
      withDestinationPath: "../outside")
    try fixture.archive("context")
    try fixture.install("curl", Self.fakeCurl)
    for service in ["git", "recipe", "contexts"] {
      let result = try fixture.run(["build", service])
      #expect(result.status != 0 && result.calls.isEmpty)
    }
    let archive = try fixture.run(["build", "archive"])
    #expect(archive.status != 0 && archive.calls.compactMap(\.first) == ["curl"])
    #expect(archive.output.contains("symbolic link outside"))
  }

  @Test func nativeBuildAcceptsPlainHttpContextRecipe() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {build: "https://example.test/source/Dockerfile"}
        """)
    defer { fixture.remove() }
    try fixture.install("curl", Self.fakeCurl)

    let result = try fixture.run(["build"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.compactMap(\.first) == ["curl", "build"])
    let context = try #require(result.calls.last?.last)
    #expect(result.calls.last?.dropLast().last == context + "/Dockerfile")
    #expect(!FileManager.default.fileExists(atPath: context))
  }

  @Test func nativeAndBuildxBuildsConsumeOneStdinSource() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {build: "-"}
          recipe: {build: {context: ".", dockerfile: "-"}}
          invalid: {build: {context: "-", dockerfile: "-"}}
        """)
    defer { fixture.remove() }
    try fixture.write("context/Dockerfile", "FROM scratch\n")
    try fixture.archive("context")
    try fixture.install("docker", Self.fakeBuildx)
    let text = Data("FROM scratch\n".utf8)
    let archive = try Data(contentsOf: fixture.directory.appendingPathComponent("context.tar.gz"))

    let printed = try fixture.run(["build", "--print", "app", "recipe"], stdin: Data())
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let targets = try Value.parseJSON(printed.output)["target"]
    #expect(targets["app"]["context"] == "-")
    #expect(targets["recipe"]["dockerfile"] == "-")
    #expect(printed.calls.isEmpty)

    for (flags, services, input) in [
      ([], ["app"], text), ([], ["app"], archive), ([], ["recipe"], text),
      (["--builder=remote", "--check"], ["app"], text),
      (["--builder=remote", "--check"], ["app"], archive),
      (["--builder=remote", "--check"], ["recipe"], text),
    ] {
      let built = try fixture.run(["build"] + flags + services, stdin: input)
      try #require(built.status == 0, Comment(rawValue: built.output))
      #expect(built.calls.compactMap(\.first) == [flags.isEmpty ? "build" : "docker"])
    }
    for services in [["app", "recipe"], ["invalid"]] {
      let invalid = try fixture.run(["build"] + services, stdin: text)
      #expect(invalid.status != 0 && invalid.calls.isEmpty)
      #expect(invalid.output.contains("stdin"))
    }
    let dryRun = try fixture.run(["--dry-run", "build", "app"], stdin: Data())
    #expect(dryRun.status == 0 && dryRun.calls.isEmpty)
    let empty = try fixture.run(["build", "app"], stdin: Data())
    #expect(empty.status != 0 && empty.calls.isEmpty)
    #expect(empty.output.contains("stdin is empty"))
  }

  @Test func authenticatedGitUsesDeclaredSecretsAndCanRetainMetadata() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: "https://example.test/repo.git?keep-git-dir&submodules=false"
              secrets:
                - {source: auth, target: GIT_AUTH_TOKEN.example.test}
          ssh:
            build:
              context: "git@example.test:org/repo.git#release"
              ssh: [default]
          implicit:
            build: {context: "ssh://git@example.test/org/repo.git"}
        secrets:
          auth: {environment: EXAMPLE_GIT_TOKEN}
        """)
    defer { fixture.remove() }
    try fixture.install("git", Self.fakeGit)
    try fixture.write(".env", "EXAMPLE_GIT_TOKEN=example-test-only\n")

    let print = try fixture.run(["build", "--print", "app"])
    #expect(print.status == 0 && print.calls.isEmpty)
    #expect(!print.output.contains("example-test-only"))
    let built = try fixture.run(
      ["build", "app"], environment: ["TEST_GIT_AUTH": "1", "TEST_GIT_RETAIN": "1"])
    try #require(built.status == 0, Comment(rawValue: built.output))
    #expect(!built.calls.joined().contains { $0.contains("example-test-only") })
    #expect(!built.output.contains("example-test-only"))
    #expect(!built.calls.contains { $0.starts(with: ["git", "submodule"]) })

    let ssh = try fixture.run(
      ["build", "ssh"],
      environment: [
        "SSH_AUTH_SOCK": "/explicit-agent",
        "TEST_GIT_SSH": "1",
      ])
    try #require(ssh.status == 0, Comment(rawValue: ssh.output))
    #expect(
      ssh.calls.contains([
        "git", "remote", "add", "origin", "ssh://git@example.test/~/org/repo.git",
      ]))
    #expect(
      ssh.calls.contains(["git", "fetch", "--quiet", "--depth=1", "--", "origin", "release"]))
    #expect(ssh.calls.last?.contains("--ssh") == true)

    let implicit = try fixture.run(
      ["build", "implicit"],
      environment: [
        "SSH_AUTH_SOCK": "/explicit-agent",
        "TEST_GIT_SSH": "1",
        "TEST_GIT_SUBMODULES": "1",
      ])
    try #require(implicit.status == 0, Comment(rawValue: implicit.output))
    #expect(
      implicit.calls.contains(["git", "fetch", "--quiet", "--depth=1", "--", "origin", "HEAD"]))
    #expect(implicit.calls.contains { $0.starts(with: ["git", "submodule", "update"]) })
    let apple = try #require(implicit.calls.last)
    #expect(apple.first == "build" && !apple.contains("--ssh"))

    try fixture.write(".env", "SSH_AUTH_SOCK=/from-project\n")
    let unavailable = try fixture.run(["build", "implicit"])
    #expect(unavailable.status != 0 && unavailable.calls.isEmpty)
    #expect(unavailable.output.contains("requires SSH_AUTH_SOCK"))
  }

  private static let fakeCurl = #"""
    #!/bin/sh
    printf 'curl' >> "$COMPOSE_TEST_LOG"
    for arg in "$@"; do printf '\t%s' "$arg" >> "$COMPOSE_TEST_LOG"; done
    printf '\n' >> "$COMPOSE_TEST_LOG"
    [ "${TEST_CURL_EXIT:-0}" = 0 ] || exit "$TEST_CURL_EXIT"
    while [ "$1" != --output ]; do shift; done
    case "$4" in
      */Dockerfile) printf 'FROM scratch\n' > "$2" ;;
      */context.tar.gz) cp "$HOME/context.tar.gz" "$2" ;;
      *) exit 23 ;;
    esac
    """#

  private static let fakeGit = #"""
    #!/bin/sh
    [ -z "${GIT_EXEC_PATH:-}" ] || exit 31
    root=$2
    shift 6
    if [ "$1" = submodule ]; then
      [ "${SSH_AUTH_SOCK+x}${GIT_SSH_COMMAND+x}${GIT_SSH_VARIANT+x}" = "" ] || exit 46
      [ "$GIT_ALLOW_PROTOCOL" = "http:https:git" ] || exit 47
    fi
    if [ "$1" = fetch ]; then
      if [ "${TEST_GIT_SSH:-0}" = 1 ]; then
        [ "$GIT_ALLOW_PROTOCOL" = 'http:https:git:ssh' ] || exit 31
        [ "$SSH_AUTH_SOCK" = '/explicit-agent' ] || exit 41
        case "$GIT_SSH_COMMAND" in *StrictHostKeyChecking=yes*) ;; *) exit 42 ;; esac
      elif [ "${TEST_GIT_AUTH:-0}" = 1 ]; then
        [ "$GIT_CONFIG_KEY_0" = 'http.https://example.test/repo.git.extraHeader' ] || exit 43
        [ "$GIT_CONFIG_VALUE_0" = 'Authorization: Basic eC1hY2Nlc3MtdG9rZW46ZXhhbXBsZS10ZXN0LW9ubHk=' ] || exit 44
        [ "$GIT_CONFIG_VALUE_1" = false ] || exit 45
      else
        [ "$GIT_ALLOW_PROTOCOL" = 'http:https:git' ] || exit 31
      fi
    fi
    printf 'git' >> "$COMPOSE_TEST_LOG"
    for arg in "$@"; do printf '\t%s' "$arg" >> "$COMPOSE_TEST_LOG"; done
    printf '\n' >> "$COMPOSE_TEST_LOG"
    case "$1" in
      init) mkdir "$root/.git" ;;
      checkout)
        mkdir -p "$root/component/custom" "$root/component/module"
        touch "$root/component/module/.git"
        if [ "${TEST_GIT_SUBMODULES:-0}" = 1 ]; then touch "$root/.gitmodules"; fi
        printf 'FROM scratch\n' > "$root/component/custom/Recipe"
        printf 'FROM scratch\n' > "$root/Dockerfile" ;;
      rev-parse)
        commit=${TEST_GIT_CHECKSUM:-abcdef1234567890}
        if [ "$2" = FETCH_HEAD ]; then
          printf '%s\n' "${TEST_GIT_TAG_OBJECT:-$commit}"
        else
          printf '%s\n' "$commit"
        fi ;;
    esac
    """#

  @Test(arguments: ["build", "up", "run", "plain"])
  func namedBuilderAppliesOnlyBuildQuietFlags(command: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            build: {dockerfile_inline: "FROM scratch"}
        """)
    defer { fixture.remove() }
    try fixture.install("bake-fixture", Self.fakeBuildx)
    try fixture.install(
      "docker",
      #"""
      #!/bin/sh
      printf 'buildx stdout\n'
      printf 'buildx stderr\n' >&2
      exec ./bake-fixture "$@"
      """#)
    let arguments: [String]
    switch command {
    case "build": arguments = ["build", "--quiet", "app"]
    case "up": arguments = ["up", "--no-start", "--build", "--quiet-build", "app"]
    case "run": arguments = ["run", "--rm", "-T", "--no-deps", "--build", "--quiet", "app", "true"]
    default: arguments = ["build", "app"]
    }
    let quiet = command == "build" || command == "up"
    let result = try fixture.run(
      ["--progress", "plain"] + arguments,
      environment: ["BUILDX_BUILDER": "remote", "TEST_BAKE_LOAD_DENIED": "1"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let bake = try #require(result.calls.first { $0.starts(with: ["docker", "buildx", "bake"]) })
    let progress = try #require(bake.firstIndex(of: "--progress"))
    #expect(bake.dropFirst(progress + 1).first == (quiet ? "quiet" : "plain"))
    #expect(result.output.contains("buildx stdout") == !quiet)
    #expect(result.output.contains("buildx stderr"))
  }

  @Test(arguments: [0, 61])
  func quietNamedBuilderFinishesWithStdoutHeldByAChild(status: Int) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            build: {dockerfile_inline: "FROM scratch"}
        """)
    defer { fixture.remove() }
    let gate = fixture.directory.appendingPathComponent("holder-gate")
    try #require(mkfifo(gate.path, 0o600) == 0)
    let descriptor = open(gate.path, O_RDWR | O_CLOEXEC)
    try #require(descriptor >= 0)
    let release = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? release.close() }
    try fixture.install("bake-fixture", Self.fakeBuildx)
    try fixture.install(
      "docker",
      #"""
      #!/usr/bin/perl
      pipe(my $reader, my $writer) or die $!;
      my $pid = fork();
      defined $pid or die $!;
      if ($pid == 0) {
        close $reader;
        close STDERR;
        $SIG{ALRM} = sub { mkdir 'holder-timeout'; exit 0; };
        alarm 15;
        open my $gate, '<', 'holder-gate' or die $!;
        syswrite STDOUT, "holder stdout\n" or die $!;
        print $writer "$$\n";
        close $writer;
        scalar <$gate>;
        exit 0;
      }
      close $writer;
      my $child = <$reader> or die 'missing holder';
      open my $record, '>', 'holder-pid' or die $!;
      print $record $child;
      close $record;
      exec './bake-fixture', @ARGV or die $!;
      """#)
    let result = try fixture.run(
      ["up", "--no-start", "--build", "--quiet-build", "app"],
      environment: [
        "BUILDX_BUILDER": "remote", "TEST_BAKE_LOAD_DENIED": "1", "TEST_BAKE_EXIT": String(status),
      ])
    #expect(result.status == Int32(status), Comment(rawValue: result.output))
    #expect(!result.output.contains("holder stdout"))
    #expect(result.calls.contains { $0.starts(with: ["image", "load"]) } == (status == 0))
    if status != 0 {
      #expect(result.output.contains("docker exited with status \(status)"))
    }
    let scratch = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!scratch.contains { $0.hasPrefix("compose-buildx-") })
    try #require(!scratch.contains("holder-timeout"))
    let record = try String(
      contentsOf: fixture.directory.appendingPathComponent("holder-pid"), encoding: .utf8)
    let holder = try #require(pid_t(record.trimmingCharacters(in: .whitespacesAndNewlines)))
    try #require(holder > 1 && kill(holder, 0) == 0)
    let exited = DispatchSemaphore(value: 0)
    let monitor = DispatchSource.makeProcessSource(identifier: holder, eventMask: .exit)
    monitor.setEventHandler { exited.signal() }
    monitor.activate()
    defer { monitor.cancel() }
    try release.write(contentsOf: Data([0x0a]))
    #expect(exited.wait(timeout: .now() + 5) == .success)
  }

  @Test(arguments: ["build", "create", "up", "run"])
  func nativeBuildSuggestsAnAvailableNamedBuilderSelector(command: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            build:
              dockerfile_inline: "FROM scratch"
              additional_contexts: {extra: "."}
        """)
    defer { fixture.remove() }
    let arguments = command == "build" ? ["build", "app"] : [command, "--build", "app"]
    let result = try fixture.run(arguments)
    #expect(result.status != 0)
    #expect(result.output.contains("build.additional_contexts"))
    let selector = command == "build" ? "--builder" : "BUILDX_BUILDER"
    #expect(result.output.contains("Select a named Buildx builder with \(selector)"))
  }

  private static let fakeBuildx = #"""
    #!/bin/sh
    printf 'docker' >> "$COMPOSE_TEST_LOG"
    for arg in "$@"; do printf '\t%s' "$arg" >> "$COMPOSE_TEST_LOG"; done
    printf '\n' >> "$COMPOSE_TEST_LOG"
    if [ "$1" = buildx ] && [ "$2" = version ]; then
      printf 'github.com/docker/buildx %s\n' "${TEST_BUILDX_VERSION:-v0.39.0}"
      exit 0
    fi
    [ "${TEST_BAKE_EXIT:-0}" = 0 ] || exit "$TEST_BAKE_EXIT"
    while [ "$1" != --file ]; do shift; done
    cp "$2" "$HOME/bake-plan"
    [ "$(stat -f %Lp "$(dirname "$2")")" = 700 ] || exit 33
    [ "$(stat -f %Lp "$2")" = 600 ] || exit 34
    secret=$(plutil -extract target.app.secret.0.src raw -o - "$2" 2>/dev/null)
    if [ -n "$secret" ]; then
      [ "$(cat "$secret")" = example-test-only ] && [ "$(stat -f %Lp "$secret")" = 600 ] || exit 35
    fi
    if [ "${TEST_BAKE_STAGED_DOCKERFILE:-0}" = 1 ]; then
      recipe=$(plutil -extract target.app.dockerfile raw -o - "$2") || exit 36
      [ "$(cat "$recipe")" = 'FROM scratch' ] || exit 36
    fi
    [ "${TEST_BAKE_SKIP_EXPORT:-0}" = 0 ] || exit 0
    for target in app base_lib; do
      tarball=$(plutil -extract "target.$target.output.0.dest" raw -o - "$2" 2>/dev/null)
      if [ -n "$tarball" ]; then
        tag=$(plutil -extract "target.$target.tags.0" raw -o - "$2")
        if [ "${TEST_BAKE_LOAD_DENIED:-0}" = 1 ] && [ "$tag" = denied:1 ]; then
          printf 'fake OCI export for denied:1' > "$tarball"
        elif [ "$tag" = fixture-base:1 ]; then
          printf 'fake OCI export for fixture-base:1' > "$tarball"
        else
          printf 'fake OCI export' > "$tarball"
        fi
      fi
    done
    """#

  @Test func printsBakeTargetsWithoutLaunchingTheBuilderOrResolvingSecretContents() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          base.lib:
            build: {dockerfile_inline: "FROM scratch"}
          app:
            image: example/app:v1
            build:
              context: ./src
              args: {TAG: from-file}
              tags: [example/app:extra]
              additional_contexts: {base: "service:base.lib"}
              secrets: [token]
              platforms: [linux/arm64, linux/amd64]
          unrelated: {build: .}
        secrets:
          token: {environment: BUILD_TOKEN}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "BUILD_TOKEN=do-not-print\n")
    let result = try fixture.run([
      "build", "--print", "--build-arg", "TAG=from-cli", "--no-cache", "--push", "app",
    ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.isEmpty)
    #expect(!result.output.contains("do-not-print"))
    let plan = try Value.parseJSON(result.output)
    #expect(plan["group"]["default"]["targets"] == ["app", "base_lib"])
    let app = plan["target"]["app"]
    #expect(app["args"] == ["TAG": "from-cli"])
    #expect(app["contexts"] == ["base": "target:base_lib"])
    #expect(app["secret"] == ["id=token,type=env,env=BUILD_TOKEN"])
    #expect(app["tags"] == ["example/app:extra", "example/app:v1"])
    #expect(app["output"] == ["type=image,push=true"])
    #expect(app["no-cache"] == true)
    #expect(plan["target"]["base_lib"]["dockerfile-inline"] == "FROM scratch")
    #expect(plan["target"]["unrelated"].isNull)
    let lint = try fixture.run(["build", "--print", "--check", "app"])
    #expect(try Value.parseJSON(lint.output)["target"]["app"]["call"] == "lint")
    #expect(lint.calls.isEmpty)
  }

  @Test func bakeTargetsOnlyCollideWithServicesInThePlan() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          dot.name:
            build: {dockerfile_inline: FROM scratch}
          dot_name:
            build: {dockerfile_inline: FROM scratch}
          app:
            build:
              dockerfile_inline: FROM base
              additional_contexts: {base: "service:dot_name"}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)

    let printed = try fixture.run(["build", "--print", "app"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let direct = try Value.parseJSON(printed.output)
    #expect(direct["group"]["default"]["targets"] == ["app", "dot_name"])
    #expect(direct["target"]["app"]["contexts"] == ["base": "target:dot_name"])
    #expect(direct["target"]["dot_name_"].isNull)

    let full = try fixture.run(["build", "--print", "app", "dot.name", "dot_name"])
    try #require(full.status == 0, Comment(rawValue: full.output))
    let all = try Value.parseJSON(full.output)
    #expect(all["group"]["default"]["targets"] == ["app", "dot_name", "dot_name_"])
    #expect(all["target"]["app"]["contexts"] == ["base": "target:dot_name_"])

    let check = try fixture.run(["build", "--builder=remote", "--check", "app"])
    try #require(check.status == 0, Comment(rawValue: check.output))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let execution = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(execution["group"] == direct["group"])
    #expect(execution["target"]["app"]["contexts"] == direct["target"]["app"]["contexts"])
  }

  @Test func buildArgumentValidationPreservesTheInputSyntax() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: FROM scratch
              args: ['TRAIL =value', ' GOOD=allowed']
        """)
    defer { fixture.remove() }
    for flags in [["build", "--print"], ["config", "--no-normalize"], ["config", "--quiet"]] {
      let result = try fixture.run(flags)
      #expect(result.status == 1 && result.output.contains("trailing space"))
      #expect(result.calls.isEmpty)
    }
    let raw = try fixture.run(["config", "--no-interpolate", "--format=json"])
    #expect(raw.status == 0 && raw.output.contains("TRAIL =value"))
    let declaration = """
      services:
        app:
          build:
            dockerfile_inline: FROM scratch
            args: {"TRAIL ": value}
      """
    let mapped = try fixture.run(
      ["-f", "-", "config", "--format=json"], stdin: Data(declaration.utf8))
    try #require(mapped.status == 0, Comment(rawValue: mapped.output))
    #expect(
      try Value.parseJSON(mapped.output)["services"]["app"]["build"]["args"] == ["TRAIL ": "value"])
    let merged = try fixture.run(
      ["-f", "compose.yaml", "-f", "-", "config", "--quiet"], stdin: Data(declaration.utf8))
    #expect(merged.status == 1 && merged.output.contains("trailing space"))
  }

  @Test func buildArgumentsDistinguishAnEmptyNameFromAnUnassignedValue() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          bare: {build: {args: ['']}}
          assigned: {build: {args: ['=value']}}
        """)
    defer { fixture.remove() }
    let args = ["config", "--format=json"]
    let resolved = try fixture.run(args)
    try #require(resolved.status == 0, Comment(rawValue: resolved.output))
    let services = try Value.parseJSON(resolved.output)["services"]
    #expect(services["bare"]["build"]["args"].isNull)
    #expect(services["assigned"]["build"]["args"] == ["": "value"])
    let raw = try fixture.run(args + ["--no-normalize"])
    try #require(raw.status == 0, Comment(rawValue: raw.output))
    #expect(try Value.parseJSON(raw.output)["services"]["bare"]["build"]["args"] == ["": .null])

    let printed = try fixture.run(["build", "--print"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let targets = try Value.parseJSON(printed.output)["target"]
    #expect(targets["bare"]["args"].isNull)
    #expect(targets["assigned"]["args"] == ["": "value"])
    #expect(printed.calls.isEmpty)

    let override = try fixture.run(["build", "--print", "--build-arg==override", "assigned"])
    try #require(override.status == 0, Comment(rawValue: override.output))
    #expect(try Value.parseJSON(override.output)["target"]["assigned"]["args"] == ["": "override"])
    #expect(override.calls.isEmpty)
  }

  @Test func bakeDistinguishesEmptyContextsAndPathsEndingWithEquals() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: ""
              ssh: [agent=, signing=./key=]
          other:
            build:
              additional_contexts: ["=./src"]
        """)
    defer { fixture.remove() }
    let plan = try fixture.run(["build", "--print"])
    try #require(plan.status == 0, Comment(rawValue: plan.output))
    let targets = try Value.parseJSON(plan.output)["target"]
    #expect(targets["app"].object["context"] == nil)
    #expect(targets["app"]["ssh"] == ["agent", .string("signing=\(fixture.directory.path)/key=")])
    #expect(targets["other"]["contexts"] == ["": .string("\(fixture.directory.path)/src")])
    #expect(plan.calls.isEmpty)
  }

  @Test func bakePlansNormalizeSSHFlagsAndAgentIDs() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: FROM scratch
              ssh: [agent=]
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)

    let agent = try fixture.run(["build", "--print", "--ssh="])
    try #require(agent.status == 0, Comment(rawValue: agent.output))
    #expect(try Value.parseJSON(agent.output)["target"]["app"]["ssh"] == ["agent", "default"])
    #expect(agent.calls.isEmpty)

    let flags = ["--ssh=ignored=/synthetic/key", "--ssh=selected="]
    let printed = try fixture.run(["build", "--print"] + flags)
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    #expect(try Value.parseJSON(printed.output)["target"]["app"]["ssh"] == ["agent", "selected"])

    let check = try fixture.run(["build", "--builder=remote", "--check"] + flags)
    try #require(check.status == 0, Comment(rawValue: check.output))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let execution = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(execution["target"]["app"]["ssh"] == ["agent", "selected"])
    let command = try #require(check.calls.first)
    #expect(command.contains("ssh"))
    #expect(!command.contains("fs.read=/synthetic/key"))

    for flag in ["--ssh=invalid", "--memory=invalid"] {
      let invalid = try fixture.run(["build", "--print", flag])
      #expect(invalid.status != 0)
      #expect(invalid.calls.isEmpty)
    }
  }

  @Test func bakePrintAcceptsDockerMemorySizesWithoutEmittingThem() throws {
    let fixture = try ImageFixture(
      configuration: "services: {app: {build: {dockerfile_inline: FROM scratch}}}")
    defer { fixture.remove() }
    let arguments = ["build", "--print"]
    let plain = try fixture.run(arguments)
    try #require(plain.status == 0, Comment(rawValue: plain.output))
    for size in ["+1", "1e3", "1.", ".25g", "25.5MiB"] {
      let rendered = try fixture.run(arguments + ["--memory=\(size)"])
      #expect(rendered.status == 0, Comment(rawValue: rendered.output))
      #expect(rendered.output == plain.output)
      #expect(rendered.calls.isEmpty)
    }
    for size in ["1ki", "-1"] {
      let invalid = try fixture.run(arguments + ["--memory=\(size)"])
      #expect(invalid.status != 0)
      #expect(invalid.output.contains("invalid build memory limit"))
      #expect(invalid.calls.isEmpty)
    }
  }

  @Test(arguments: [("serviceA", "project-serviceA"), ("unresolved", "-unresolved")])
  func printsBakeTagsBeforeNativeImageValidation(service: String, tag: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          serviceA:
            build: {dockerfile_inline: "FROM scratch"}
          unresolved:
            image: ${MISSING_BAKE_IMAGE_PREFIX:-}-unresolved
            build: {dockerfile_inline: "FROM scratch"}
        """)
    defer { fixture.remove() }

    let plan = try fixture.run(["build", "--print", service])
    try #require(plan.status == 0, Comment(rawValue: plan.output))
    #expect(try Value.parseJSON(plan.output)["target"][service]["tags"] == [.string(tag)])
    #expect(plan.calls.isEmpty)

    let native = try fixture.run(["build", service])
    #expect(native.status != 0)
    #expect(native.output.contains("invalid image reference '\(tag)'"))
    #expect(native.calls.isEmpty)
  }

  @Test func bakePlansIncludeRuntimeDependenciesOfLinkedBuildsWhenRequested() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: FROM toolchain
              additional_contexts: {toolchain: 'service:tool.chain'}
          tool.chain:
            profiles: [internal]
            depends_on: [helper]
            build: {dockerfile_inline: FROM scratch}
          helper:
            build: {dockerfile_inline: FROM scratch}
          unrelated:
            build: {dockerfile_inline: FROM scratch}
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)

    let direct = try fixture.run(["build", "--print", "app"])
    try #require(direct.status == 0, Comment(rawValue: direct.output))
    let directPlan = try Value.parseJSON(direct.output)
    #expect(directPlan["group"]["default"]["targets"] == ["app", "tool_chain"])
    #expect(directPlan["target"]["helper"]["dockerfile-inline"] == "FROM scratch")

    let recursive = try fixture.run(["build", "--print", "--with-dependencies", "app"])
    try #require(recursive.status == 0, Comment(rawValue: recursive.output))
    let recursivePlan = try Value.parseJSON(recursive.output)
    #expect(recursivePlan["group"]["default"]["targets"] == ["app", "helper", "tool_chain"])
    #expect(recursivePlan["target"]["unrelated"].isNull)

    let check = try fixture.run([
      "build", "--builder=remote", "--check", "--with-dependencies", "app",
    ])
    try #require(check.status == 0, Comment(rawValue: check.output))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let checkPlan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(checkPlan["group"]["default"]["targets"] == ["app", "helper", "tool_chain"])
    #expect(checkPlan["target"]["helper"]["call"] == "lint")
    #expect(checkPlan["target"]["app"]["contexts"] == ["toolchain": "target:tool_chain"])
  }

  @Test func bakePrintUsesTheServiceAndProjectBuildPlatforms() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build: {dockerfile_inline: FROM scratch}
          explicit:
            platform: linux/arm64
            build: {dockerfile_inline: FROM scratch}
          multi:
            platform: linux/arm64
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/arm64, linux/amd64]
          restricted:
            profiles: [restricted]
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/arm64]
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "DOCKER_DEFAULT_PLATFORM=linux/amd64\n")

    let printed = try fixture.run(["build", "--print", "--check", "app", "explicit", "multi"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let targets = try Value.parseJSON(printed.output)["target"]
    #expect(targets["app"]["platforms"] == ["linux/amd64"])
    #expect(targets["explicit"]["platforms"] == ["linux/arm64"])
    #expect(targets["multi"]["platforms"] == ["linux/arm64", "linux/amd64"])
    #expect(targets["app"]["call"] == "lint")
    #expect(printed.calls.isEmpty)

    let selected = try fixture.run(["build", "--print", "restricted"])
    try #require(selected.status == 0, Comment(rawValue: selected.output))
    #expect(
      try Value.parseJSON(selected.output)["target"]["restricted"]["platforms"] == ["linux/arm64"])
    #expect(selected.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func bakePrintKeepsRuntimeTargetsWithProfileGatedContextsUsable(withDependencies: Bool) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            depends_on: [runtime]
            build: {dockerfile_inline: FROM scratch}
          runtime:
            build:
              dockerfile_inline: FROM builder
              additional_contexts: {builder: 'service:toolchain'}
          toolchain:
            profiles: [internal]
            build: {dockerfile_inline: FROM scratch}
        """)
    defer { fixture.remove() }

    let flags = withDependencies ? ["--with-dependencies"] : []
    let printed = try fixture.run(["build", "--print"] + flags + ["app"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let plan = try Value.parseJSON(printed.output)
    let expectedTargets = withDependencies ? ["app", "runtime", "toolchain"] : ["app"]
    #expect(plan["group"]["default"]["targets"].strings == expectedTargets)
    #expect(plan["target"]["runtime"]["contexts"] == ["builder": "target:toolchain"])
    #expect(plan["target"]["toolchain"]["dockerfile-inline"] == "FROM scratch")
    #expect(printed.calls.isEmpty)
  }

  @Test func bakePrintAppliesTheDockerDefaultOnlyToInitiallyActiveProfiles() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: FROM dependency
              additional_contexts: {dependency: 'service:dependency'}
          dependency:
            profiles: [toolchain]
            build: {dockerfile_inline: FROM scratch}
          explicit:
            profiles: [toolchain]
            platform: linux/amd64
            build: {dockerfile_inline: FROM scratch}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "DOCKER_DEFAULT_PLATFORM=linux/arm64\n")

    let linked = try fixture.run(["build", "--print", "app", "explicit"])
    try #require(linked.status == 0, Comment(rawValue: linked.output))
    let targets = try Value.parseJSON(linked.output)["target"]
    #expect(targets["app"]["platforms"] == ["linux/arm64"])
    #expect(targets["app"]["contexts"] == ["dependency": "target:dependency"])
    #expect(targets["dependency"]["dockerfile-inline"] == "FROM scratch")
    #expect(targets["dependency"]["platforms"].isNull)
    #expect(targets["explicit"]["platforms"] == ["linux/amd64"])
    #expect(linked.calls.isEmpty)

    let enabled = try fixture.run(["--profile=toolchain", "build", "--print", "app"])
    try #require(enabled.status == 0, Comment(rawValue: enabled.output))
    #expect(
      try Value.parseJSON(enabled.output)["target"]["dependency"]["platforms"] == ["linux/arm64"])
    #expect(enabled.calls.isEmpty)
  }

  @Test(arguments: [["up", "--detach"], ["create"]])
  func lifecycleRejectsAnExplicitBuildPlatformConflictBeforeReusingAnImage(command: [String]) throws
  {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            pull_policy: never
            network_mode: none
            platform: ${SERVICE_PLATFORM:-linux/arm64}
            build:
              dockerfile_inline: FROM scratch
              platforms: ['${BUILD_PLATFORM:-linux/amd64}']
          independent: {image: 'present:1', pull_policy: never, network_mode: none}
          dependent:
            image: present:1
            pull_policy: never
            network_mode: none
            depends_on: [app]
        """)
    defer { fixture.remove() }

    let dryRun = ["--dry-run"] + command
    for flags in [[], ["--no-build"]] {
      for selection in [[], ["app"], ["independent"], ["dependent"]] {
        let args = dryRun + flags + selection
        let result = try fixture.run(args)
        #expect(result.status != 0, Comment(rawValue: args.joined(separator: " ")))
        #expect(result.output.contains("platform"), Comment(rawValue: result.output))
        #expect(result.output.contains("linux/arm64"), Comment(rawValue: result.output))
        #expect(result.calls.isEmpty)
        #expect(!result.output.contains("[dry-run] container create"))
      }

      for platform in ["linux/arm64", "linux/arm64/v8", "linux/aarch64"] {
        let result = try fixture.run(
          dryRun + flags + ["app"],
          environment: [
            "SERVICE_PLATFORM": platform, "BUILD_PLATFORM": platform,
            "DOCKER_DEFAULT_PLATFORM": "linux/amd64",
          ])
        try #require(result.status == 0, Comment(rawValue: result.output))
        #expect(result.calls.contains(["image", "inspect", "present:1"]))
        #expect(result.output.contains("[dry-run] container create project-app-1"))
        #expect(!result.output.contains("[dry-run] container build"))
      }
    }

    let mixedAliases = try fixture.run(
      dryRun + ["--no-build", "app"],
      environment: ["SERVICE_PLATFORM": "linux/arm64/v8", "BUILD_PLATFORM": "linux/arm64"])
    #expect(mixedAliases.status != 0)
    #expect(mixedAliases.output.contains("linux/arm64/v8"), Comment(rawValue: mixedAliases.output))
    #expect(mixedAliases.calls.isEmpty)
  }

  @Test(arguments: [["up", "--detach"], ["create"]])
  func lifecycleChecksExplicitBuildPlatformsOnlyInActiveProfiles(command: [String]) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            profiles: [tools]
            image: present:1
            pull_policy: never
            network_mode: none
            platform: linux/arm64
            build: {dockerfile_inline: FROM scratch, platforms: [linux/amd64]}
          independent: {image: 'present:1', pull_policy: never, network_mode: none}
        """)
    defer { fixture.remove() }

    let dryRun = ["--dry-run"] + command + ["--no-build"]
    let inactive = try fixture.run(dryRun + ["independent"])
    try #require(inactive.status == 0, Comment(rawValue: inactive.output))
    #expect(inactive.output.contains("[dry-run] container create project-independent-1"))
    #expect(!inactive.output.contains("project-app-1"))

    for args in [dryRun + ["app"], ["--profile=tools"] + dryRun + ["independent"]] {
      let active = try fixture.run(args)
      #expect(active.status != 0)
      #expect(active.output.contains("linux/arm64"), Comment(rawValue: active.output))
      #expect(active.calls.isEmpty)
    }
  }

  @Test func lifecycleValidatesTheDockerDefaultBeforeReusingAnImage() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          plain: {image: 'present:1', pull_policy: never, network_mode: none}
          gated:
            profiles: [tools]
            image: present:1
            pull_policy: never
            network_mode: none
            build: {dockerfile_inline: FROM scratch, platforms: [linux/amd64, linux/s390x]}
            develop: {watch: [{action: sync, path: compose.yaml, target: /compose.yaml}]}
          dependent:
            profiles: [tools]
            image: present:1
            pull_policy: never
            network_mode: none
            depends_on: [gated]
        """)
    defer { fixture.remove() }

    let environment = ["DOCKER_DEFAULT_PLATFORM": "linux/arm64"]
    for args in [
      ["create", "gated"],
      ["create", "--no-build", "gated"],
      ["--profile=tools", "create", "--no-build"],
      ["up", "--no-start", "--no-build", "--no-deps", "dependent"],
      ["run", "-d", "--no-deps", "gated"],
      ["watch", "--no-up", "gated"],
    ] {
      let conflict = try fixture.run(["--dry-run"] + args, environment: environment)
      #expect(conflict.status != 0, Comment(rawValue: conflict.output))
      #expect(conflict.output.contains("service gated build.platforms"))
      #expect(conflict.output.contains("DOCKER_DEFAULT_PLATFORM=linux/arm64"))
      #expect(conflict.calls.isEmpty)
    }

    let reuse = try fixture.run(["--dry-run", "create", "--no-build", "gated"])
    #expect(reuse.status == 0, Comment(rawValue: reuse.output))
    #expect(reuse.output.contains("[dry-run] container create project-gated-1"))
    #expect(reuse.calls.contains(["image", "inspect", "present:1"]))

    let unselected = try fixture.run(
      ["--dry-run", "--profile=tools", "create", "--no-build", "plain"], environment: environment)
    #expect(unselected.status == 0, Comment(rawValue: unselected.output))
    #expect(unselected.output.contains("[dry-run] container create project-plain-1"))
    #expect(!unselected.output.contains("project-gated-1"))

    let noDependencies = try fixture.run(
      ["--dry-run", "run", "-d", "--no-deps", "dependent"], environment: environment)
    #expect(noDependencies.status == 0, Comment(rawValue: noDependencies.output))
    #expect(!noDependencies.output.contains("project-gated-1"))
  }

  @Test(arguments: ["default", "remote"])
  func standaloneBuildUsesTheDockerDefaultOnlyForInitiallyActiveProfiles(builder: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          normal:
            build: {dockerfile_inline: FROM scratch}
          app:
            profiles: [toolchain]
            build: {dockerfile_inline: FROM scratch, platforms: [linux/amd64]}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "DOCKER_DEFAULT_PLATFORM=linux/arm64\n")
    try fixture.install("docker", Self.fakeBuildx)

    let command = ["build", "--builder=\(builder)"] + (builder == "remote" ? ["--check"] : [])
    let targeted = try fixture.run(command + ["app"])
    try #require(targeted.status == 0, Comment(rawValue: targeted.output))
    if builder == "remote" {
      let path = fixture.directory.appendingPathComponent("bake-plan")
      let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
      #expect(plan["target"]["app"]["platforms"] == ["linux/amd64"])
    } else {
      let build = try #require(targeted.calls.first { $0.first == "build" })
      let flags = zip(build, build.dropFirst()).compactMap { $0 == "--platform" ? $1 : nil }
      #expect(flags == ["linux/amd64"])
    }

    let enabled = try fixture.run(["--profile=toolchain"] + command + ["app"])
    #expect(enabled.status != 0 && enabled.output.contains("build.platforms"))
    #expect(enabled.calls.isEmpty)

    let enabledWithoutTarget = try fixture.run(["--profile=toolchain"] + command + ["normal"])
    #expect(enabledWithoutTarget.status != 0)
    #expect(enabledWithoutTarget.output.contains("service app build.platforms"))
    #expect(enabledWithoutTarget.calls.isEmpty)
  }

  @Test func bakePrintValidatesTheDefaultPlatformAgainstActiveServices() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {build: {dockerfile_inline: FROM scratch}}
          restricted:
            profiles: [extra]
            build: {dockerfile_inline: FROM scratch, platforms: [linux/arm64]}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "DOCKER_DEFAULT_PLATFORM=linux/amd64\n")

    let withoutProfile = try fixture.run(["build", "--print", "app"])
    try #require(withoutProfile.status == 0, Comment(rawValue: withoutProfile.output))
    #expect(
      try Value.parseJSON(withoutProfile.output)["target"]["app"]["platforms"] == ["linux/amd64"])
    let active = try fixture.run(["--profile=extra", "build", "--print", "app"])
    #expect(active.status != 0)
    #expect(active.output.contains("service restricted build.platforms"))
    #expect(active.output.contains("DOCKER_DEFAULT_PLATFORM=linux/amd64"))
    #expect(active.calls.isEmpty)
  }

  @Test func bakePrintResolvesTheDockerfileDirectoryAndPreservesUlimitValues() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: ./alias
              dockerfile: Dockerfile.custom
              ulimits: {core: 0, memlock: -1, nofile: {soft: 512, hard: 1024}, nproc: 256}
          missing: {build: {context: ./missing}}
        """)
    defer { fixture.remove() }
    try fixture.write("real/actual", "FROM scratch\n")
    let files = FileManager.default
    try files.createSymbolicLink(
      atPath: fixture.directory.appendingPathComponent("alias").path, withDestinationPath: "real")
    try files.createSymbolicLink(
      atPath: fixture.directory.appendingPathComponent("real/Dockerfile.custom").path,
      withDestinationPath: "actual")

    let printed = try fixture.run(["build", "--print", "app", "missing"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let targets = try Value.parseJSON(printed.output)["target"]
    let app = targets["app"]
    #expect(app["context"] == .string(fixture.directory.appendingPathComponent("alias").path))
    let recipe = fixture.directory.resolvingSymlinksInPath().appendingPathComponent(
      "real/Dockerfile.custom")
    #expect(app["dockerfile"] == .string(recipe.path))
    #expect(app["ulimits"] == ["core=0:0", "memlock=-1", "nofile=512:1024", "nproc=256"])
    #expect(
      targets["missing"]["dockerfile"]
        == .string(fixture.directory.appendingPathComponent("missing/Dockerfile").path))
    #expect(printed.calls.isEmpty)
  }

  @Test func namedBuildxUsesDockerProxyDefaultsWithoutExportingThemInPrintMode() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: FROM scratch
              args: [HTTPS_PROXY=project, NO_PROXY, ALL_PROXY, ftp_proxy=]
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    try fixture.write(".env", "NO_PROXY=.project.invalid\n")
    let namedContext = "fixture-context"
    let socket = "unix://\(fixture.directory.path)/unused.sock"
    let directSocket = "unix://\(fixture.directory.path)/unused-direct.sock"
    let defaultProxy = "http://default.invalid:8080"
    let directProxy = "http://fixture-user:fixture-password@direct.invalid:8080"
    let contextProxy = "http://named.invalid:8080"
    let contextPath =
      "contexts/meta/2e66c62a31398f39d416a25081bff218c22df185c1bf8bbeb6948dbd48cfaa6c"
    try fixture.write(
      "docker-config/\(contextPath)/meta.json",
      """
      {"Name": "\(namedContext)", "Endpoints": {"docker": {"Host": "\(socket)"}}}
      """)
    try fixture.write(
      "docker-config/config.json",
      """
      {"currentContext": "\(namedContext)", "proxies": {
        "default": {"httpProxy": "\(defaultProxy)", "noProxy": ".default.invalid"},
        "\(socket)": {"httpProxy": "\(contextProxy)", "allProxy": "socks5://named.invalid:1080"},
        "\(directSocket)": {"httpProxy": "\(directProxy)", "httpsProxy": "https://secure.invalid:8080",
                            "ftpProxy": "ftp://direct.invalid:21"}
      }}
      """)
    let build = ["build", "--build-arg=HTTPS_PROXY=cli", "app"]
    let config = fixture.directory.appendingPathComponent("docker-config").path
    let context = ["DOCKER_CONFIG": config, "DOCKER_CONTEXT": namedContext]
    let direct = context.merging(["DOCKER_HOST": directSocket]) { _, host in host }
    let plan = fixture.directory.appendingPathComponent("bake-plan")
    for flags in [["--print"], ["--print", "--builder=remote"]] {
      let printed = try fixture.run(build + flags, environment: direct)
      try #require(printed.status == 0)
      #expect(printed.calls.isEmpty)
      #expect(!printed.output.contains("fixture-password"))
      #expect(
        try Value.parseJSON(printed.output)["target"]["app"]["args"] == [
          "HTTPS_PROXY": "cli", "NO_PROXY": ".project.invalid", "ftp_proxy": "",
        ])
    }

    let native = try fixture.run(build, environment: direct)
    try #require(native.status == 0)
    #expect(native.calls.flatMap { $0 }.contains("HTTPS_PROXY=cli"))
    #expect(!native.calls.flatMap { $0 }.contains { $0.contains("fixture-password") })
    let check = build + ["--builder=remote", "--check"]
    let explicit = try fixture.run(check, environment: direct)
    try #require(explicit.status == 0)
    #expect(!explicit.output.contains("fixture-password"))
    #expect(!explicit.calls.flatMap { $0 }.contains { $0.contains("fixture-password") })
    var args = try Value.parseJSON(String(contentsOf: plan, encoding: .utf8))["target"]["app"][
      "args"]
    #expect(args["HTTP_PROXY"] == .string(directProxy))
    #expect(args["http_proxy"] == .string(directProxy))
    #expect(args["FTP_PROXY"] == "ftp://direct.invalid:21")
    #expect(args["ftp_proxy"] == "")
    #expect(args["HTTPS_PROXY"] == "cli")
    #expect(args["https_proxy"] == "https://secure.invalid:8080")
    #expect(args["NO_PROXY"] == ".project.invalid")
    #expect(args["no_proxy"].isNull)

    let named = try fixture.run(check, environment: context)
    try #require(named.status == 0)
    args = try Value.parseJSON(String(contentsOf: plan, encoding: .utf8))["target"]["app"]["args"]
    #expect(args["HTTP_PROXY"] == .string(contextProxy))
    #expect(args["ALL_PROXY"] == "socks5://named.invalid:1080")
    #expect(args["all_proxy"] == "socks5://named.invalid:1080")

    let fallback = try fixture.run(
      check, environment: ["DOCKER_CONFIG": config, "DOCKER_HOST": socket + ".unconfigured"])
    try #require(fallback.status == 0)
    args = try Value.parseJSON(String(contentsOf: plan, encoding: .utf8))["target"]["app"]["args"]
    #expect(args["HTTP_PROXY"] == .string(defaultProxy))
    #expect(args["NO_PROXY"] == ".project.invalid")
    #expect(args["no_proxy"] == ".default.invalid")
  }

  @Test func namedBuildxResolvesRelativeDockerConfigFromInvocationDirectory() throws {
    let configuration = """
      services:
        app: {build: {dockerfile_inline: "FROM scratch"}}
        helper: {build: {dockerfile_inline: "FROM scratch"}}
      """
    let fixture = try ImageFixture(configuration: configuration)
    defer { fixture.remove() }
    try fixture.write("project/compose.yaml", configuration)
    try fixture.write(
      ".docker-test/config.json",
      #"{"proxies":{"default":{"httpProxy":"http://invocation.invalid:8080"}}}"#)
    try fixture.write(
      "project/.docker-test/config.json",
      #"{"proxies":{"default":{"httpProxy":"http://project.invalid:8080"}}}"#)
    try fixture.install("fake-buildx", Self.fakeBuildx)
    try fixture.install(
      "docker",
      #"""
      #!/bin/sh
      [ "$PWD" -ef "$HOME/project" ] || exit 51
      proxy=$(plutil -extract proxies.default.httpProxy raw -o - "$DOCKER_CONFIG/config.json") || exit 52
      [ "$proxy" = 'http://invocation.invalid:8080' ] || exit 53
      exec "$HOME/fake-buildx" "$@"
      """#)

    let result = try fixture.run(
      [
        "-f", "project/compose.yaml", "--parallel", "1", "build", "--builder=remote", "--check",
        "app", "helper",
      ],
      environment: ["DOCKER_CONFIG": ".docker-test"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.count == 2)
    #expect(result.calls.first == ["docker", "buildx", "version"])
    #expect(result.calls.last?.contains("--jobs") == true)
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(plan["target"]["app"]["args"]["HTTP_PROXY"] == "http://invocation.invalid:8080")
  }

  @Test func bakePrintPreservesLiteralTemplatesAndDelimitedSecretPaths() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              context: './%{ if true }context%{ endif }'
              dockerfile_inline: 'FROM scratch # %{ if true }recipe%{ endif }'
              args: {ARGUMENT: '%{ if true }arg%{ endif }'}
              labels: {example.label: '$${untouched}', 'example.${literal}': key, '%{literal}': directive}
              secrets: [token]
        secrets:
          token: {file: './private,token'}
        """)
    defer { fixture.remove() }

    let printed = try fixture.run(["build", "--print", "--check"])
    try #require(printed.status == 0, Comment(rawValue: printed.output))
    let target = try Value.parseJSON(printed.output)["target"]["app"]
    #expect(target["context"].string?.hasSuffix("/%%{ if true }context%%{ endif }") == true)
    #expect(target["dockerfile-inline"] == "FROM scratch # %%{ if true }recipe%%{ endif }")
    #expect(target["args"]["ARGUMENT"] == "%%{ if true }arg%%{ endif }")
    #expect(target["labels"]["example.label"] == "$${untouched}")
    #expect(target["labels"]["example.$${literal}"] == "key")
    #expect(target["labels"]["%%{literal}"] == "directive")
    let source = fixture.directory.appendingPathComponent("private,token").path
    #expect(target["secret"] == [.string("id=token,type=file,\"src=\(source)\"")])
    #expect(printed.calls.isEmpty)
  }

  @Test func omitsExternalBuildSecretsFromBakeTargets() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM scratch"
              secrets: [{source: certificate, target: cert}, token]
          external-only:
            build:
              dockerfile_inline: "FROM scratch"
              secrets: [certificate]
        secrets:
          certificate: {external: true}
          token: {environment: BUILD_TOKEN}
        """)
    defer { fixture.remove() }

    let result = try fixture.run(["build", "--print"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let targets = try Value.parseJSON(result.output)["target"]
    #expect(targets["app"]["secret"] == ["id=token,type=env,env=BUILD_TOKEN"])
    #expect(targets["external-only"]["secret"].isNull)
    #expect(result.calls.isEmpty)

    let native = try fixture.run(["build", "app"])
    #expect(native.status != 0)
    #expect(native.output.contains("uses external build secret 'certificate'"))
    #expect(native.calls.isEmpty)
  }

  @Test func buildsUseProjectEnvironmentWithoutReadingServiceEnvFiles() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            env_file: missing.env
            environment: {RUNTIME_ONLY: service}
            build:
              dockerfile_inline: "FROM scratch"
              args: [FROM_DOTENV, SHELL_OVERRIDE, EXPLICIT_EMPTY=, RUNTIME_ONLY]
        """)
    defer { fixture.remove() }
    try fixture.write(
      ".env", "FROM_DOTENV=project\nSHELL_OVERRIDE=project\nEXPLICIT_EMPTY=project\n")
    try fixture.install("docker", Self.fakeBuildx)
    let environment = ["SHELL_OVERRIDE": "shell"]

    let plan = try fixture.run(["build", "--print"], environment: environment)
    try #require(plan.status == 0, Comment(rawValue: plan.output))
    let expected: Value = [
      "FROM_DOTENV": "project", "SHELL_OVERRIDE": "shell", "EXPLICIT_EMPTY": "",
    ]
    #expect(try Value.parseJSON(plan.output)["target"]["app"]["args"] == expected)
    #expect(plan.calls.isEmpty)

    let native = try fixture.run(["build"], environment: environment)
    try #require(native.status == 0, Comment(rawValue: native.output))
    let command = try #require(native.calls.first)
    #expect(
      Set(zip(command, command.dropFirst()).compactMap { $0 == "--build-arg" ? $1 : nil })
        == ["FROM_DOTENV=project", "SHELL_OVERRIDE=shell", "EXPLICIT_EMPTY="])

    let check = try fixture.run(["build", "--builder=remote", "--check"], environment: environment)
    try #require(check.status == 0, Comment(rawValue: check.output))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let target = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))["target"]["app"]
    #expect(target["args"] == expected)

    let config = try fixture.run(["config", "--quiet"])
    #expect(config.status != 0 && config.output.contains("missing.env not found"))
  }

  @Test func createChecksTheBuildRecipeOnlyWhenItNeedsToBuild() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            build:
              dockerfile_inline: "FROM scratch"
              additional_contexts: {data: "."}
        """)
    defer { fixture.remove() }

    for policy in ["missing", "always"] {
      let preview = try fixture.run(["--dry-run", "create", "--pull", policy])
      try #require(preview.status == 0, Comment(rawValue: preview.output))
      #expect(preview.output.contains("[dry-run] container image pull denied:1"))
      #expect(!preview.output.contains("[dry-run] container build"))
    }

    let denied = try fixture.run(["create", "--pull", "always"])
    #expect(denied.status != 0 && denied.output.contains("build.additional_contexts"))
    #expect(denied.calls.contains(["image", "pull", "denied:1"]))
    let explicit = try fixture.run(["--dry-run", "create", "--pull", "never"])
    #expect(explicit.status != 0 && explicit.output.contains("build.additional_contexts"))
    #expect(!explicit.calls.contains { $0.starts(with: ["image", "pull"]) })
  }

  @Test(arguments: ["1", "3"])
  func createUsesAnImageBuiltByAnotherSelectedService(limit: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {image: 'denied:1', network_mode: none}
          maker:
            image: denied:1
            network_mode: none
            build: {dockerfile_inline: 'FROM scratch'}
        """)
    defer { fixture.remove() }
    let preview = ["--parallel", limit, "--dry-run", "create", "--pull", "never"]
    let absent = try fixture.run(preview + ["app"])
    #expect(absent.status != 0 && absent.output.contains("no usable local image"))
    let noBuild = try fixture.run(preview + ["--no-build"])
    #expect(noBuild.status != 0 && noBuild.output.contains("--no-build"))
    let together = try fixture.run(preview)
    try #require(together.status == 0, Comment(rawValue: together.output))
    #expect(together.output.contains("[dry-run] container build denied:1"))
    #expect(together.output.contains("[dry-run] container create project-app-1"))
    #expect(!together.output.contains("image pull"))

    let result = try fixture.run(["--parallel", limit, "create", "app", "maker"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(result.calls.filter { $0.starts(with: ["image", "pull"]) }.count == 1)
    #expect(result.calls.filter { $0.first == "build" }.count == 1)
    #expect(result.calls.filter { $0.first == "create" }.count == 2)
  }

  @Test func createSharesOnlyThePlatformsSelectedForPullOrBuild() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app: {image: 'denied:1', network_mode: none, pull_policy: never, platform: linux/amd64}
          peer: {image: 'denied:1', network_mode: none, pull_policy: always, platform: linux/amd64}
          maker:
            image: denied:1
            network_mode: none
            pull_policy: build
            build: {dockerfile_inline: 'FROM scratch', platforms: [linux/arm64, linux/amd64]}
          arm:
            image: denied:1
            network_mode: none
            pull_policy: build
            build: {dockerfile_inline: 'FROM scratch', platforms: [linux/arm64]}
          hook:
            image: present:1
            network_mode: none
            pull_policy: never
            pre_start: [{image: 'denied:1', command: [setup], platform: linux/amd64}]
        """)
    defer { fixture.remove() }
    let preview = ["--dry-run", "create"]
    for consumer in ["app", "hook"] {
      for producer in ["maker", "peer"] {
        let result = try fixture.run(preview + [consumer, producer])
        try #require(result.status == 0, Comment(rawValue: result.output))
        #expect(result.output.contains("[dry-run] container create project-\(consumer)-1"))
        #expect(result.output.contains("image pull") == (producer == "peer"))
      }
      let wrongPlatform = try fixture.run(preview + [consumer, "arm"])
      #expect(wrongPlatform.status != 0 && wrongPlatform.output.contains("linux/amd64"))
    }
    let disabled = try fixture.run(preview + ["--no-build", "app", "maker"])
    #expect(disabled.status != 0 && disabled.output.contains("--no-build"))
  }

  @Test(arguments: [true, false])
  func lifecycleNamedBuildPublishesOnlyMissingLinkedImages(reuseLocal: Bool) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            pull_policy: build
            network_mode: none
            build:
              dockerfile_inline: FROM base
              additional_contexts: {base: 'service:base.lib'}
          base.lib:
            image: fixture-base:1
            pull_policy: never
            profiles: [build-only]
            network_mode: none
            build: {dockerfile_inline: FROM scratch}
          consumer:
            image: fixture-base:1
            pull_policy: never
            network_mode: none
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    if reuseLocal { try fixture.write("built-fixture-base", "") }
    let result = try fixture.run(
      ["create", "app", reuseLocal ? "base.lib" : "consumer"],
      environment: ["BUILDX_BUILDER": "remote", "TEST_BAKE_LOAD_DENIED": "1"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let launch = try #require(result.calls.firstIndex { $0.first == "create" })
    let loads = result.calls[..<launch].filter { $0.starts(with: ["image", "load", "--input"]) }
    #expect(loads.count == (reuseLocal ? 1 : 2))
    #expect(result.calls.filter { $0.first == "create" }.map(\.last).contains("fixture-base:1"))

    let path = fixture.directory.appendingPathComponent("bake-plan")
    let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    let expectedTargets = reuseLocal ? ["app"] : ["app", "base_lib"]
    #expect(plan["group"]["default"]["targets"].strings == expectedTargets)
    #expect(plan["target"]["app"]["contexts"]["base"] == "target:base_lib")
    #expect(
      plan["target"]["base_lib"]["output"].array.first?["type"].string
        == (reuseLocal ? "cacheonly" : "oci"))
  }

  @Test(arguments: [true, false])
  func lifecycleAppliesTheDefaultOnlyToSelectedBuildContexts(profileEnabled: Bool) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            network_mode: none
            build:
              dockerfile_inline: FROM base
              additional_contexts: {base: 'service:base.lib'}
          base.lib:
            profiles: [tools]
            image: fixture-base:1
            network_mode: none
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/amd64, linux/s390x]
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let environment = [
      "BUILDX_BUILDER": "remote", "DOCKER_DEFAULT_PLATFORM": "linux/arm64",
      "TEST_BAKE_LOAD_DENIED": "1",
    ]
    let arguments =
      profileEnabled ? ["--profile=tools", "create", "--build"] : ["create", "--build"]
    let result = try fixture.run(arguments + ["app"], environment: environment)
    try #require(result.status == 0, Comment(rawValue: result.output))
    let path = fixture.directory.appendingPathComponent("bake-plan")
    let plan = try Value.parseJSON(String(contentsOf: path, encoding: .utf8))
    #expect(plan["target"]["app"]["platforms"] == ["linux/arm64"])
    #expect(plan["target"]["base_lib"]["platforms"] == ["linux/amd64", "linux/s390x"])
    #expect(result.calls.filter { $0.first == "create" }.count == 1)

    let selected = try fixture.run(arguments + ["app", "base.lib"], environment: environment)
    #expect(selected.status != 0 && selected.output.contains("service base.lib build.platforms"))
    #expect(selected.calls.isEmpty)
  }

  @Test(arguments: ["remote", "default"], [true, false])
  func lifecycleFallbackPublishesTagsOnlyAfterPullFailure(builder: String, pullSucceeds: Bool)
    throws
  {
    let useBuildx = builder == "remote"
    let appBuild =
      useBuildx
      ? "{dockerfile_inline: FROM base, additional_contexts: {base: 'service:base.lib'}}"
      : "{dockerfile_inline: FROM scratch, tags: ['fixture-alias:1']}"
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: denied:1
            pull_policy: always
            network_mode: none
            build: \(appBuild)
          base.lib:
            image: fixture-base:1
            profiles: [build-only]
            build: {dockerfile_inline: FROM scratch, tags: ['fixture-alias:1']}
          consumer:
            image: fixture-alias:1
            pull_policy: never
            network_mode: none
        """)
    defer { fixture.remove() }
    try fixture.install("docker", Self.fakeBuildx)
    let result = try fixture.run(
      ["--parallel", "1", "create", "app", "consumer"],
      environment: [
        "BUILDX_BUILDER": builder,
        "TEST_BAKE_LOAD_DENIED": "1",
        "TEST_PULL_DENIED_SUCCEEDS": pullSucceeds ? "1" : "0",
      ])
    let pull = try #require(result.calls.firstIndex { $0 == ["image", "pull", "denied:1"] })
    let build = result.calls.firstIndex {
      $0.first == "build" || $0.starts(with: ["docker", "buildx", "bake"])
    }
    if pullSucceeds {
      #expect(result.status != 0 && result.output.contains("fixture-alias:1"))
      #expect(build == nil)
      #expect(!result.calls.contains { $0.first == "create" })
    } else {
      try #require(result.status == 0, Comment(rawValue: result.output))
      let build = try #require(build)
      let launch = try #require(result.calls.firstIndex { $0.first == "create" })
      #expect(pull < build && build < launch)
      if useBuildx {
        #expect(
          result.calls[..<launch].contains([
            "image", "tag", "--", "fixture-base:1", "fixture-alias:1",
          ]))
      } else {
        #expect(result.calls[build].contains("fixture-alias:1"))
      }
      #expect(result.calls.filter { $0.first == "create" }.map(\.last).contains("fixture-alias:1"))
    }
  }

  @Test(arguments: ["success", "failed-build", "wrong-platform", "incomplete-import"])
  func nativeBuildCombinesPlatformsBeforePublishingTags(_ outcome: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: example/app:release
            build:
              dockerfile_inline: FROM scratch
              platforms: [linux/arm64, linux/amd64]
              cache_to: [type=inline]
              tags: [example/app:extra]
        """)
    defer { fixture.remove() }
    for arch in ["arm64", "amd64"] {
      let platform = outcome == "wrong-platform" ? "arm64" : arch
      let index = """
        {"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json",
        "digest":"sha256:\(digest(arch))","size":476,"platform":{"architecture":"\(platform)","os":"linux"}}]}
        """
      try fixture.write("content/blobs/sha256/" + digest(index), index)
      try fixture.write(arch, "sha256:" + digest(index))
    }
    try fixture.install(
      "container",
      #"""
      #!/bin/sh
      set -eu
      case "$1 $2" in
        'system status') printf '{"paths":{"appRoot":"%s"}}\n' "$PWD" ;;
        'build --tag')
          shift 2
          tag=$1; shift
          arch=
          cache=
          while [ "$#" -gt 0 ]; do
            case "$1" in
              --platform) test -z "$arch" || exit 72; arch=${2#linux/}; shift ;;
              --cache-out) cache=$2; shift ;;
              --tag) exit 73 ;;
              --file) test "$(cat "$2")" = 'FROM scratch' || exit 74; shift ;;
            esac
            shift
          done
          test "$cache" = type=inline || exit 77
          case "$tag" in example/app:*) exit 75 ;; esac
          printf '%s\n' "$arch" >>built
          echo "$tag" >>temporary
          if [ "$OUTCOME" = failed-build ] && [ "$arch" = amd64 ]; then exit 47; fi
          cp "$arch" "image-${tag##*:}"
          ;;
        'image inspect')
          if [ -e "image-${3##*:}" ]; then
            printf '[{"configuration":{"descriptor":{"digest":"%s"}}}]\n' "$(cat "image-${3##*:}")"
          else
            cat imported
          fi
          ;;
        'image load')
          mkdir loaded
          tar -xf "$4" -C loaded
          /usr/bin/perl -MJSON::PP -MDigest::SHA=sha256_hex -e '
            sub readfile { open my $f, "<", shift or die $!; local $/; return <$f> }
            my $roots = decode_json(readfile("loaded/index.json"))->{manifests};
            die unless @$roots == 1;
            my $root = $roots->[0];
            my $name = $root->{annotations}{"io.containerd.image.name"};
            open my $tags, ">>", "temporary" or die $!;
            print $tags "$name\n";
            my $bytes = readfile("loaded/blobs/sha256/".substr($root->{digest}, 7));
            die unless $root->{digest} eq "sha256:".sha256_hex($bytes) && length($bytes) == $root->{size};
            my $variants = decode_json($bytes)->{manifests};
            die unless join(",", map { $_->{platform}{architecture} } @$variants) eq "arm64,amd64";
            pop @$variants if $ENV{OUTCOME} eq "incomplete-import";
            print encode_json([{configuration=>{descriptor=>$root}, variants=>$variants}]);
          ' >imported
          ;;
        'image tag') echo "$5" >>published ;;
        'image delete') shift 2; for arg do case "$arg" in -*) ;; *) echo "$arg" >>deleted ;; esac; done ;;
        *) exit 76 ;;
      esac
      """#)
    let result = try fixture.run(["build", "-q"], environment: ["OUTCOME": outcome])
    func lines(_ name: String) throws -> [String] {
      let file = fixture.directory.appendingPathComponent(name)
      if !FileManager.default.fileExists(atPath: file.path) { return [] }
      return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
    }
    try #require(try lines("built") == ["arm64", "amd64"], Comment(rawValue: result.output))
    let temporary = try lines("temporary")
    #expect(Set(temporary).count == temporary.count)
    #expect(try lines("deleted").sorted() == temporary.sorted())
    let published = try lines("published")
    if outcome == "success" {
      #expect(result.status == 0 && result.output.isEmpty, Comment(rawValue: result.output))
      #expect(published == ["example/app:release", "example/app:extra"])
    } else {
      #expect(result.status != 0 && published.isEmpty)
      if outcome == "failed-build" { #expect(result.status == 47) }
    }
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!leftovers.contains { $0.hasPrefix("compose-build-") })
  }

  @Test func exportsRegistryAndInlineBuildCachesThroughAppleContainer() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM scratch"
              cache_to:
                - registry.test:5000/cache:one
                - 'type=inline'
                - 'ref=registry.test:5000/cache:two,TYPE=registry,mode=max'
        """)
    defer { fixture.remove() }

    let result = try fixture.run(["build", "--builder", "default", "app"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let build = try #require(result.calls.first { $0.first == "build" })
    let exports = zip(build, build.dropFirst()).compactMap { flag, value in
      flag == "--cache-out" ? value : nil
    }
    #expect(
      exports == [
        "type=registry,ref=registry.test:5000/cache:one",
        "type=inline",
        "type=registry,mode=max,ref=registry.test:5000/cache:two",
      ])
  }

  @Test(arguments: [
    ("cache_from: ['type=registry,ref=registry.test/cache']", "build.cache_from"),
    ("cache_to: ['type=local,dest=cache']", "requires an inline or registry cache"),
    ("cache_to: ['type=registry,mode=max']", "requires a valid registry repository or tag"),
    (
      #"cache_to: ['type=registry,ref="registry.test/cache"']"#,
      "requires registry references or CSV key=value attributes"
    ),
    (
      "cache_to: ['type=registry,ref=registry.test/cache,']",
      "requires registry references or CSV key=value attributes"
    ),
    (
      "cache_to: ['type=registry,ref=registry.test/cache,note=\u{00E9}']",
      "requires printable ASCII attributes"
    ),
    (
      "cache_to: [registry.test/cache]\n      platforms: [linux/arm64, linux/amd64]",
      "with multiple platforms"
    ),
  ])
  func rejectsUnsupportedAppleBuildCaches(setting: String, expected: String) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM scratch"
              \(setting)
        """)
    defer { fixture.remove() }

    let result = try fixture.run(["build", "--builder", "default", "app"])
    #expect(result.status == 1)
    #expect(result.output.contains(expected), Comment(rawValue: result.output))
    #expect(!result.calls.contains { $0.first == "build" })
  }

  @Test(arguments: [("1", true), ("True", true), ("false", false), ("invalid", false)])
  func inlineCacheBuildArgumentEnablesTheNativeExporter(_ value: String, _ enabled: Bool) throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build:
              dockerfile_inline: "FROM scratch"
              args: {BUILDKIT_INLINE_CACHE: '\(value)'}
        """)
    defer { fixture.remove() }
    let result = try fixture.run(["build", "--builder", "default", "app"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let build = try #require(result.calls.first { $0.first == "build" })
    #expect(build.contains("BUILDKIT_INLINE_CACHE=\(value)"))
    #expect(build.contains("type=inline") == enabled)
  }

  @Test func acceptsRegistryCacheCSVThroughAppleContainer() throws {
    let fixture = try ImageFixture(
      configuration: #"""
        services:
          app:
            image: registry.test:5000/app:1
            build:
              dockerfile_inline: "FROM scratch"
              cache_to:
                - ""
                - 'registry.test:5000/cache:one,registry.test:5000/cache:two'
                - '"registry.test:5000/cache:three"'
                - '"""registry.test:5000/cache:four"""'
                - 'TYPE=registry,ref=registry.test:5000/cache:secure,mode=max,"note=a,b""c"'
                - "type=registry,ref=registry.test:5000/cache:insecure,registry.insecure=true\r\n"
                - 'type=registry,ref=registry.test:5000/cache:one'
        """#)
    defer { fixture.remove() }

    let result = try fixture.run([
      "--insecure-registry", "registry.test:5000", "build", "--builder", "default", "app",
    ])
    try #require(result.status == 0, Comment(rawValue: result.output))
    let build = try #require(result.calls.first { $0.first == "build" })
    #expect(build.starts(with: ["build", "--tag", "registry.test:5000/app:1"]))
    #expect(!build.contains("--output"))
    #expect(!result.calls.contains { $0.starts(with: ["image", "push"]) })
    let exports = zip(build, build.dropFirst()).compactMap { flag, value in
      flag == "--cache-out" ? value : nil
    }
    #expect(
      exports == [
        "type=registry,ref=registry.test:5000/cache:one",
        "type=registry,ref=registry.test:5000/cache:two",
        "type=registry,ref=registry.test:5000/cache:three",
        "type=registry,ref=registry.test:5000/cache:four",
        #"type=registry,mode=max,"note=a,b""c",ref=registry.test:5000/cache:secure"#,
        "type=registry,ref=registry.test:5000/cache:insecure,registry.insecure=true",
      ])
  }

  @Test func plansBuildFlagsAndStagesSecrets() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          base:
            build:
              dockerfile_inline: "FROM scratch"
          app:
            image: example/app:1
            depends_on: [base]
            build:
              context: ./src
              dockerfile: Appfile
              target: release
              platforms: [linux/arm64]
              tags: [example/app:test]
              args: [FROM_ENV, OVERRIDE=yaml, EMPTY=]
              secrets:
                - source: build_token
                  target: token
        secrets:
          build_token:
            environment: COMPOSE_IMAGE_TEST_TOKEN
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "FROM_ENV=project\nCOMPOSE_IMAGE_TEST_TOKEN=example-test-only\n")
    try fixture.write("src/Appfile", "FROM scratch AS release\n")

    let result = try fixture.run([
      "build", "--with-dependencies", "--build-arg", "OVERRIDE=cli", "--pull", "--no-cache",
      "--quiet", "app",
    ])
    #expect(result.status == 0, Comment(rawValue: result.output))
    let builds = result.calls.filter { $0.first == "build" }
    #expect(builds.count == 2)
    let base = try #require(builds.first)
    let app = try #require(builds.last)
    #expect(base.contains("project-base"))
    #expect(app.contains("example/app:1"))
    #expect(app.contains("example/app:test"))
    #expect(app.contains("EMPTY="))
    #expect(app.contains("FROM_ENV=project"))
    #expect(app.contains("OVERRIDE=cli"))
    #expect(app.contains("release"))
    #expect(app.contains("linux/arm64"))
    #expect(app.contains("--no-cache"))
    #expect(app.contains("--pull"))
    #expect(result.output.isEmpty)
    #expect(app.contains(fixture.directory.appendingPathComponent("src/Appfile").path))
    #expect(app.last == fixture.directory.appendingPathComponent("src").path)
    #expect(!app.contains { $0.contains("example-test-only") })
    let staged = try #require(app.first { $0.hasPrefix("id=token,src=") })
    let stagedPath = String(staged.dropFirst("id=token,src=".count))
    #expect(!FileManager.default.fileExists(atPath: stagedPath))
  }

  @Test func separatesMissingImagesFromInspectionFailuresBeforePulling() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          cached: {image: 'present:1', platform: linux/arm64}
          wrong_platform: {image: 'present:1', platform: linux/amd64}
          absent: {image: 'missing:1'}
          broken: {image: 'broken:1'}
        """)
    defer { fixture.remove() }

    let failed = try fixture.run([
      "pull", "--policy", "missing", "--ignore-pull-failures", "absent", "broken",
    ])
    #expect(failed.status != 0)
    #expect(failed.output.contains("image service unavailable"))
    #expect(!failed.calls.contains { $0.starts(with: ["image", "pull"]) })

    let success = try fixture.run([
      "pull", "--policy", "missing", "--quiet", "cached", "wrong_platform", "absent",
    ])
    #expect(success.status == 0, Comment(rawValue: success.output))
    #expect(
      success.calls.prefix { !$0.starts(with: ["image", "pull"]) }.compactMap(\.last) == [
        "present:1", "missing:1",
      ])
    #expect(
      Set(success.calls.filter { $0.starts(with: ["image", "pull"]) }) == [
        ["image", "pull", "--platform", "linux/amd64", "--progress", "none", "present:1"],
        ["image", "pull", "--progress", "none", "missing:1"],
      ])
  }

  @Test func pullFetchesSelectedMountSourcesAndDeduplicatesRunningImages() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            volumes:
              - {type: image, source: present:1, target: /runtime}
              - {type: image, source: assets:1, target: /assets}
              - {type: image, source: never:1, target: /other}
          skipped:
            image: alpine:1
            pull_policy: never
            volumes:
              - {type: image, source: ignored:1, target: /skipped}
          assets:
            image: assets:1
            build: .
          unselected:
            image: not-chosen:1
        """)
    defer { fixture.remove() }
    let result = try fixture.run(["pull", "--quiet", "app", "assets", "skipped"])
    try #require(result.status == 0, Comment(rawValue: result.output))
    #expect(
      Set(result.calls.filter { $0.starts(with: ["image", "pull"]) }) == [
        ["image", "pull", "--progress", "none", "present:1"],
        ["image", "pull", "--progress", "none", "assets:1"],
        ["image", "pull", "--progress", "none", "never:1"],
      ])

    let missing = try fixture.run([
      "pull", "--quiet", "--policy", "missing", "--ignore-buildable", "app", "assets",
    ])
    try #require(missing.status == 0, Comment(rawValue: missing.output))
    #expect(
      missing.calls.filter { $0.starts(with: ["image", "pull"]) } == [
        ["image", "pull", "--progress", "none", "never:1"]
      ])
  }

  @Test func pullAndBuildUseTheDotenvApplePlatform() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: app:1
            volumes: [{type: image, source: 'assets:1', target: /assets}]
            pre_start: [{image: 'init:1', command: [prepare]}]
          builder:
            image: builder:1
            build: {dockerfile_inline: 'FROM scratch'}
        """)
    defer { fixture.remove() }
    try fixture.write(".env", "CONTAINER_DEFAULT_PLATFORM=linux/amd64\n")

    let pull = try fixture.run(["pull", "--quiet", "--policy", "always", "app"])
    try #require(pull.status == 0, Comment(rawValue: pull.output))
    #expect(
      Set(pull.calls.filter { $0.starts(with: ["image", "pull"]) }) == [
        ["image", "pull", "--platform", "linux/amd64", "--progress", "none", "app:1"],
        ["image", "pull", "--platform", "linux/amd64", "--progress", "none", "assets:1"],
        ["image", "pull", "--platform", "linux/amd64", "--progress", "none", "init:1"],
      ])

    let print = try fixture.run(["build", "--print", "builder"])
    try #require(print.status == 0, Comment(rawValue: print.output))
    let plan = try Value.parseJSON(print.output)
    #expect(plan["target"]["builder"]["platforms"] == ["linux/amd64"])
  }

  @Test func pullAndUpDeduplicateMatchingPlatformRequests() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          implicit:
            image: present:1
            network_mode: none
            pull_policy: always
          arm:
            image: present:1
            network_mode: none
            platform: linux/arm64
            pull_policy: always
          amd:
            image: present:1
            network_mode: none
            platform: linux/amd64
            pull_policy: always
          consumer:
            image: missing:1
            network_mode: none
            volumes:
              - {type: image, source: 'present:1', target: /one}
              - {type: image, source: 'present:1', target: /two}
          unselected: {image: 'ignored:1'}
        """)
    defer { fixture.remove() }
    let selected = ["implicit", "arm", "amd", "consumer"]
    for defaultPlatform in ["", "linux/arm64"] {
      let environment = ["DOCKER_DEFAULT_PLATFORM": defaultPlatform]
      let expectedCount = defaultPlatform.isEmpty ? 3 : 2
      let pull = try fixture.run(
        ["pull", "--quiet", "--policy", "always"] + selected,
        environment: environment)
      try #require(pull.status == 0, Comment(rawValue: pull.output))
      let pulls = pull.calls.filter {
        $0.starts(with: ["image", "pull"]) && $0.last == "present:1"
      }
      #expect(pulls.count == expectedCount)
      #expect(
        pulls.filter { !$0.contains("--platform") }.count == (defaultPlatform.isEmpty ? 1 : 0))
      #expect(pulls.filter { $0.contains("linux/arm64") }.count == 1)
      #expect(pulls.filter { $0.contains("linux/amd64") }.count == 1)
      #expect(!pull.calls.contains { $0.last == "ignored:1" })

      let up = try fixture.run(
        ["--dry-run", "up", "--no-start", "--pull", "always"] + selected,
        environment: environment)
      try #require(up.status == 0, Comment(rawValue: up.output))
      #expect(
        up.output.split(whereSeparator: \.isNewline).filter {
          $0 == "[dry-run] container image pull present:1"
        }.count == expectedCount)
      #expect(!up.output.contains("ignored:1"))
    }
  }

  @Test func pullAndUpHonorPolicyOverridesForMountedImages() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          cached:
            image: present:1
            network_mode: none
            pull_policy: always
            volumes: [{type: image, source: 'missing:1', target: /mount}]
          builder:
            image: local:1
            network_mode: none
            build: {dockerfile_inline: 'FROM scratch'}
            volumes:
              - {type: image, source: 'present:1', target: /cached}
              - {type: image, source: 'missing:1', target: /missing}
        """)
    defer { fixture.remove() }
    let never = try fixture.run(["pull", "--policy", "never", "cached"])
    try #require(never.status == 0, Comment(rawValue: never.output))
    #expect(!never.calls.contains { $0.starts(with: ["image", "pull"]) })

    let missing = try fixture.run(["pull", "--policy", "if_not_present", "cached"])
    try #require(missing.status == 0, Comment(rawValue: missing.output))
    #expect(
      missing.calls.filter { $0.starts(with: ["image", "pull"]) }.compactMap(\.last)
        == ["missing:1"])

    let refresh = try fixture.run(["pull", "--policy", "daily", "cached"])
    try #require(refresh.status == 0, Comment(rawValue: refresh.output))
    #expect(
      refresh.calls.filter { $0.starts(with: ["image", "pull"]) }.compactMap(\.last).sorted()
        == ["missing:1", "present:1"])

    for policy in ["build", "if_not_present"] {
      let up = try fixture.run(["--dry-run", "up", "--no-start", "--pull", policy, "cached"])
      try #require(up.status == 0, Comment(rawValue: up.output))
      #expect(up.output.contains("[dry-run] container image pull missing:1"))
      #expect(!up.output.contains("[dry-run] container image pull present:1"))
    }

    let forced = try fixture.run([
      "--dry-run", "up", "--no-start", "--build", "--pull", "always", "builder",
    ])
    try #require(forced.status == 0, Comment(rawValue: forced.output))
    #expect(forced.output.contains("[dry-run] container build local:1"))
    #expect(forced.output.contains("[dry-run] container image pull missing:1"))
    #expect(!forced.output.contains("[dry-run] container image pull present:1"))
  }

  @Test func pullIncludesSelectedInitImagesOncePerPlatform() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            depends_on: [db]
            pre_start:
              - command: [own]
              - {image: 'tools:1', command: [first], per_replica: true}
              - {image: 'tools:1', command: [second]}
              - {image: 'tools:1', command: [third], platform: linux/amd64}
              - {image: 'assets:1', command: [fourth]}
            volumes: [{type: image, source: 'tools:1', target: /tools}]
          db:
            image: assets:1
            build: .
            pre_start: [{image: 'init-db:1', command: [seed]}]
          other:
            image: other:1
            pre_start: [{image: 'unused:1', command: [unused]}]
        """)
    defer { fixture.remove() }
    let args = ["pull", "--quiet", "--ignore-buildable"]
    let selected = try fixture.run(
      args + ["app"], environment: ["DOCKER_DEFAULT_PLATFORM": "linux/arm64"])
    try #require(selected.status == 0, Comment(rawValue: selected.output))
    let pulls = selected.calls.filter { $0.starts(with: ["image", "pull"]) }
    #expect(pulls.count == 4)
    #expect(
      Set(pulls) == [
        ["image", "pull", "--platform", "linux/arm64", "--progress", "none", "present:1"],
        ["image", "pull", "--platform", "linux/arm64", "--progress", "none", "tools:1"],
        ["image", "pull", "--platform", "linux/amd64", "--progress", "none", "tools:1"],
        ["image", "pull", "--platform", "linux/arm64", "--progress", "none", "assets:1"],
      ])
    let withDeps = try fixture.run(args + ["--include-deps", "app"])
    try #require(withDeps.status == 0, Comment(rawValue: withDeps.output))
    #expect(
      withDeps.calls.filter { $0.starts(with: ["image", "pull"]) }.compactMap(\.last).sorted()
        == ["init-db:1", "present:1", "tools:1", "tools:1"])
  }

  @Test func pullUsesParentPolicyForInitImagesAndAllowsOverrides() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            build: .
            pull_policy: build
            pre_start:
              - {command: [own]}
              - {image: 'present:1', command: [cached]}
              - {image: 'missing:1', command: [missing]}
          offline:
            image: offline:1
            pull_policy: never
            pre_start: [{image: 'offline-hook:1', command: [offline]}]
        """)
    defer { fixture.remove() }
    let inherited = try fixture.run(["pull", "--quiet", "--ignore-buildable"])
    try #require(inherited.status == 0, Comment(rawValue: inherited.output))
    #expect(
      inherited.calls.filter { $0.starts(with: ["image", "pull"]) }.compactMap(\.last)
        == ["missing:1"])
    let override = try fixture.run(["pull", "--policy", "always", "--quiet"])
    try #require(override.status == 0, Comment(rawValue: override.output))
    #expect(
      override.calls.filter { $0.starts(with: ["image", "pull"]) }.compactMap(\.last).sorted()
        == ["missing:1", "offline-hook:1", "offline:1"])
  }

  @Test func failedInitPullStopsCreationAndHonorsExplicitIgnore() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            network_mode: none
            pre_start: [{image: 'denied:1', command: [setup]}]
        """)
    defer { fixture.remove() }
    for args in [["pull", "--policy", "missing"], ["create"], ["up", "-d"]] {
      let failed = try fixture.run(args)
      #expect(failed.status == 47, Comment(rawValue: failed.output))
      #expect(
        failed.calls.contains { $0.starts(with: ["image", "pull"]) && $0.last == "denied:1" })
      #expect(!failed.calls.contains { $0.first == "create" })
    }
    let ignored = try fixture.run(["pull", "--quiet", "--ignore-pull-failures"])
    #expect(ignored.status == 0 && ignored.output.contains("denied:1"))
    let preview = try fixture.run(["--dry-run", "create"])
    #expect(
      preview.status == 0 && preview.output.contains("[dry-run] container image pull denied:1"))
    #expect(!preview.calls.contains { $0.starts(with: ["image", "pull"]) })
    let never = try fixture.run(["create", "--pull", "never"])
    #expect(never.status != 0 && never.output.contains("denied:1"))
    #expect(!never.calls.contains { $0.first == "create" || $0.starts(with: ["image", "pull"]) })
  }

  @Test func failedDependentPullCanUseAnotherSelectedServicesBuild() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            pre_start: [{image: 'denied:1', command: [setup]}]
          tools:
            image: denied:1
            build: .
            pull_policy: never
        """)
    defer { fixture.remove() }
    let alone = try fixture.run(["pull", "app"])
    #expect(alone.status == 47)
    let together = try fixture.run(["pull", "app", "tools"])
    #expect(together.status == 0, Comment(rawValue: together.output))
    #expect(
      together.calls.contains { $0.starts(with: ["image", "pull"]) && $0.last == "denied:1" })
    let skipped = try fixture.run(["pull", "--ignore-buildable"])
    #expect(skipped.status == 0)
    #expect(
      !skipped.calls.contains { $0.starts(with: ["image", "pull"]) && $0.last == "denied:1" })
  }

  @Test func pullReportsAnImageMountSourceFailure() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          app:
            image: present:1
            volumes:
              - {type: image, source: denied:1, target: /assets}
        """)
    defer { fixture.remove() }
    let args = ["pull", "--quiet", "--policy", "missing"]
    let failure = try fixture.run(args)
    #expect(failure.status == 47)
    #expect(failure.output.contains("denied:1"))
    let ignored = try fixture.run(args + ["--ignore-pull-failures"])
    #expect(ignored.status == 0)
    #expect(ignored.output.contains("denied:1"))
  }

  @Test func validatesAllBuildsBeforeMutationAndHonorsDryRun() throws {
    let fixture = try ImageFixture(
      configuration: """
        services:
          a: {image: 'example/app:1', build: {dockerfile_inline: 'FROM scratch'}}
          b: {image: 'example/app:2', build: ./absent}
        """)
    defer { fixture.remove() }

    let invalid = try fixture.run(["build"])
    #expect(invalid.status != 0)
    #expect(invalid.output.contains("build context is not a directory"))
    #expect(invalid.calls.isEmpty)

    let dryRun = try fixture.run(["--dry-run", "build", "--push", "a"])
    #expect(dryRun.status == 0, Comment(rawValue: dryRun.output))
    #expect(dryRun.calls.isEmpty)
    #expect(dryRun.output.contains("[dry-run] container build example/app:1"))
    #expect(dryRun.output.contains("[dry-run] container image push example/app:1"))
  }
}

private struct ImageFixture {
  let directory: URL

  init(configuration: String) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "compose-image-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    try write("compose.yaml", configuration)
    try write(
      "container",
      #"""
      #!/bin/sh
      action=$1
      entry=$action
      shift
      tab=$(printf '\t')
      for arg in "$@"; do entry="$entry$tab$arg"; done
      printf '%s\n' "$entry" >> "$COMPOSE_TEST_LOG"
      if [ "$action" = network ] && [ "$1" = list ]; then
          printf '[]\n'
          exit 0
      fi
      if [ "$entry" = "list${tab}--all${tab}--format${tab}json" ]; then
          printf '['
          separator=
          for record in created-*.json; do
              [ -f "$record" ] || continue
              printf '%s' "$separator"
              cat "$record"
              separator=,
          done
          printf ']\n'
          exit 0
      fi
      if [ "$action" = create ]; then
          /usr/bin/perl -MJSON::PP -e '
              my ($id, %labels);
              while (@ARGV) {
                  my $flag = shift;
                  if ($flag eq "--name") { $id = shift }
                  if ($flag eq "--label") {
                      my ($key, $value) = split /=/, shift, 2;
                      $labels{$key} = $value;
                  }
              }
              die unless $id && -f "built-denied";
              open my $out, ">", "created-$id.json" or die $!;
              print $out encode_json({
                  id => $id, status => {state => "stopped"},
                  configuration => {labels => \%labels, creationDate => "2026-01-01T00:00:00Z",
                      image => {reference => "denied:1", descriptor => {digest => "sha256:" . ("1" x 64)}}}
              });
          ' -- "$@" || exit 31
          exit 0
      fi
      if [ "$action" = system ] && [ "$1" = property ]; then
          printf '{"registry":{"domain":"%s"}}\n' "${TEST_REGISTRY:-docker.io}"
          exit 0
      fi
      if [ "$action" = system ] && [ "$1" = status ]; then
          if [ -n "${TEST_STORE_EXIT:-}" ]; then exit "$TEST_STORE_EXIT"; fi
          printf '{"paths":{"appRoot":"%s"}}\n' "$PWD"
          exit 0
      fi
      if [ "$action" = image ] && [ "$1" = push ]; then
          echo 'unexpected native image push' >&2
          exit 49
      fi
      if [ "$1" = load ]; then
          [ "${TEST_LOAD_EXIT:-0}" = 0 ] || exit "$TEST_LOAD_EXIT"
          case "$(cat "$3")" in
              'fake OCI export for denied:1') touch built-denied ;;
              'fake OCI export for fixture-base:1') touch built-fixture-base ;;
              'fake OCI export') ;;
              *) exit 30 ;;
          esac
          exit 0
      fi
      if [ "$1" = tag ] && [ "$4" = fixture-alias:1 ]; then
          [ "$3" = fixture-base:1 ] && [ -f built-fixture-base ] || exit 34
          touch built-fixture-alias
      fi
      if [ "$1" = --tag ]; then
          previous=
          last=
          for arg in "$@"; do previous=$last; last=$arg; done
          [ -f "$previous" ] && [ -d "$last" ] || exit 32
          if [ "$2" = denied:1 ]; then touch built-denied; fi
          if [ "$3" = --tag ] && [ "$4" = fixture-alias:1 ]; then touch built-fixture-alias; fi
          if [ "${TEST_GIT_RETAIN:-0}" = 1 ]; then
            [ -d "$last/.git" ] || exit 33
          else
            [ ! -e "$last/.git" ] && [ ! -e "$last/module/.git" ] || exit 33
          fi
      fi
      if [ "$1" = pull ]; then
          for arg in "$@"; do
              if [ "$arg" = denied:1 ]; then
                  if [ "${TEST_PULL_DENIED_SUCCEEDS:-0}" = 1 ]; then
                      touch built-denied
                      exit 0
                  fi
                  echo 'denied:1' >&2
                  exit 47
              fi
          done
      fi
      if [ "$action" = image ] && [ "$1" = list ]; then
          if [ -f push-images.json ]; then cat push-images.json; exit 0; fi
          printf '[{"configuration":{"name":"docker.io/library/present:1","descriptor":{"digest":"sha256:%064d","mediaType":"application/vnd.oci.image.index.v1+json","size":200}},"variants":[]}]\n' 1
          exit 0
      fi
      if [ "$1" = inspect ]; then
          if [ -f push-inspect-ref ] && [ "$2" = "$(cat push-inspect-ref)" ]; then
              cat push-inspect.json
              exit 0
          fi
          if [ "$2" = denied:1 ]; then
              architecture=${TEST_CACHED_ARCH:-}
              if [ -f built-denied ]; then architecture=${TEST_BUILT_ARCH:-}; fi
              if [ -n "$architecture" ]; then
                  printf '[{"configuration":{"descriptor":{"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111"}},"variants":[{"platform":{"os":"linux","architecture":"%s"}}]}]\n' "$architecture"
                  exit 0
              fi
          fi
          if [ "$2" = denied:1 ] && [ -f built-denied ]; then set -- inspect present:1; fi
          if [ "$2" = fixture-base:1 ] && [ -f built-fixture-base ]; then set -- inspect present:1; fi
          if [ "$2" = fixture-alias:1 ] && [ -f built-fixture-alias ]; then set -- inspect present:1; fi
          case "$2" in
              present:1|docker.io/library/present:1|registry.test:5000/app:1)
                  printf '%s\n' '[{"configuration":{"descriptor":{"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","mediaType":"application/vnd.oci.image.index.v1+json","size":200}},"variants":[{"platform":{"os":"linux","architecture":"arm64","variant":"v8"}}]}]' ;;
              broken:1)
                  printf '%s\n' 'Error: image service unavailable' >&2
                  exit 1 ;;
              *)
                  printf 'Error: image not found: %s\n' "$2" >&2
                  exit 1 ;;
          esac
      fi
      for arg in "$@"; do
          case "$arg" in
              id=token,src=*)
                  [ "$(cat "${arg#id=token,src=}")" = example-test-only ] || exit 1
                  printf '%s\n' 'secret input verified' ;;
          esac
      done
      """#)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("container").path)
  }

  func write(_ path: String, _ contents: String) throws {
    let file = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: file)
  }

  func storeImages(
    _ images: [(name: String, hex: String)], annotation: String? = nil, unreadable: [String] = []
  ) throws {
    let rows: [Value] = images.enumerated().map { index, image in
      var descriptor: Value = [
        "digest": .string("sha256:" + String(repeating: image.hex, count: 64)),
        "mediaType": "application/vnd.oci.image.index.v1+json", "size": 200,
      ]
      if index == 0, let annotation {
        descriptor["annotations"] = ["com.apple.containerization.image.name": .string(annotation)]
      }
      return [
        "configuration": ["name": .string(image.name), "descriptor": descriptor], "variants": [],
      ]
    }
    try write("push-images.json", Value.array(rows).json())
    var state: Object = [:]
    for (row, image) in zip(rows, images) {
      state[image.name] = row["configuration"]["descriptor"]
    }
    for name in unreadable {
      state[name] = [
        "digest": .string("sha256:" + String(repeating: "a", count: 64)),
        "mediaType": "application/vnd.oci.image.index.v1+json", "size": 200,
      ]
    }
    try write("state.json", Value.object(state).json())
    if let annotation, let alias = rows.first {
      try write("push-inspect-ref", annotation)
      try write("push-inspect.json", Value.array([alias]).json())
    }
  }

  func install(_ name: String, _ contents: String) throws {
    try write(name, contents)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent(name).path)
  }

  func archive(_ source: String) throws {
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.currentDirectoryURL = directory
    tar.arguments = ["-czf", "context.tar.gz", "-C", source, "."]
    try tar.run()
    tar.waitUntilExit()
    try #require(tar.terminationStatus == 0)
  }

  func remove() {
    try? FileManager.default.removeItem(at: directory)
  }

  func run(_ arguments: [String], environment: [String: String] = [:], stdin: Data? = nil) throws
    -> (
      status: Int32, output: String, calls: [[String]]
    )
  {
    let log = directory.appendingPathComponent("calls")
    try Data().write(to: log)
    let process = Process()
    process.executableURL = try composeExecutable()
    process.arguments = ["--project-name", "project"] + arguments
    process.currentDirectoryURL = directory
    process.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path, "PWD": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "TMPDIR": directory.path,
      "COMPOSE_TEST_LOG": log.path,
    ].merging(environment) { _, value in value }
    if let stdin {
      let input = directory.appendingPathComponent("stdin")
      try stdin.write(to: input)
      process.standardInput = try FileHandle(forReadingFrom: input)
    } else {
      process.standardInput = FileHandle.nullDevice
    }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let transcript = try String(contentsOf: log, encoding: .utf8)
    let calls = transcript.split(whereSeparator: \.isNewline).map {
      $0.split(separator: "\t").map(String.init)
    }
    return (process.terminationStatus, String(decoding: data, as: UTF8.self), calls)
  }
}
