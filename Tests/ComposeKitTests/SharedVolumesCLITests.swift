import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct SharedVolumesCLITests {
  @Test func usesNativeMountSyntaxThatPreservesDelimiterCharacters() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - {type: volume, source: disk, target: '/data/a,b=c', read_only: true, volume: {nocopy: true}}
            - {type: tmpfs, target: '/scratch:rw', tmpfs: {size: 2m, mode: '0700'}}
            - {type: tmpfs, target: '/scratch:ro', read_only: true, tmpfs: {mode: '0555'}}
      volumes: {disk: {external: true, name: existing_disk}}
      """)
    defer { fixture.remove() }
    try Data(#"{"id":"existing_disk","configuration":{"labels":{}}}"#.utf8)
      .write(to: fixture.directory.appendingPathComponent("volumes/existing_disk.json"))
    try fixture.succeeds(["create"])
    let arguments = try fixture.arguments("data")
    let options = zip(arguments, arguments.dropFirst())
    #expect(options.contains { $0 == "--volume" && $1 == "existing_disk:/data/a,b=c:ro" })
    #expect(
      options.contains { $0 == "--mount" && $1 == "type=tmpfs,target=/scratch:rw,size=2M,mode=700" }
    )
    #expect(
      options.contains { $0 == "--mount" && $1 == "type=tmpfs,target=/scratch:ro,mode=555,ro" })
  }

  @Test(arguments: [
    "{type: tmpfs, target: '/a:b', tmpfs: {size: 64k}}",
    "{type: tmpfs, target: '/a:b,c'}",
    "{type: volume, target: '/a:b=c'}",
  ])
  func plansMountsThatWouldChangeDuringAppleCLIParsing(_ mount: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [\(mount)]
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["--dry-run", "create"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.error.contains("container create mountcheck-data-1"))
    #expect(try fixture.volumes().isEmpty)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("actions").path))
  }

  @Test func ignoresSELinuxRelabelingOnAppleBindMounts() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - ./records:/short:ro,z
            - {type: bind, source: ./records, target: /long, bind: {selinux: Z, create_host_path: false}}
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let arguments = try fixture.arguments("data")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--volume" ? $1 : nil }
    #expect(mounts.count == 2)
    #expect(mounts.contains { $0.hasSuffix("/records:/short:ro") })
    #expect(mounts.contains { $0.hasSuffix("/records:/long") })
  }

  @Test(arguments: [
    "bind: {recursive: enabled}",
    "bind: {recursive: writable}",
    "bind: {recursive: readonly}",
    "consistency: default",
    "consistency: cached",
    "consistency: delegated",
  ])
  func appliesOrdinaryBindMountsWithExplicitDefaultOrCompatibilityOptions(_ option: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [{type: bind, source: ./records, target: /data, \(option)}]
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let arguments = try fixture.arguments("data")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--volume" ? $1 : nil }
    try #require(mounts.count == 1 && mounts[0].hasSuffix(":/data"))
    let source = URL(fileURLWithPath: String(mounts[0].dropLast(":/data".count)))
    let records = fixture.directory.appendingPathComponent("records")
    #expect(source.resolvingSymlinksInPath().path == records.resolvingSymlinksInPath().path)
  }

  @Test(arguments: [
    ("disabled", false),
    ("disabled", true),
    ("writable", true),
    ("readonly", true),
  ])
  func rejectsUnsupportedBindRecursion(_ recursion: String, readOnly: Bool) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - type: bind
              source: ./records
              target: /data
              read_only: \(readOnly)
              bind: {recursive: \(recursion)}
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1)
    #expect(result.error.contains("volumes.bind.recursive (\(recursion)"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("actions").path))
  }

  @Test(arguments: ["writable", "readonly"])
  func rejectsReadOnlyDowngradeThroughPlannedBindInheritance(_ recursion: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - {type: bind, source: ./records, target: /data, bind: {recursive: \(recursion)}}
        relay:
          image: alpine:local
          network_mode: none
          volumes_from: [data:rw]
        reader:
          image: alpine:local
          network_mode: none
          volumes_from: [relay:ro]
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1)
    #expect(result.error.contains("service reader:"))
    #expect(
      result.error.contains("volumes.bind.recursive (\(recursion) on read-only mount '/data')"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("actions").path))
  }

  @Test(arguments: ["writable", "readonly"])
  func preservesBindRecursionThroughObservedInheritance(_ recursion: String) throws {
    func project(_ mode: String) -> String {
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - {type: bind, source: ./records, target: /data, bind: {recursive: \(mode)}}
            - ./records:/control
        relay:
          image: alpine:local
          network_mode: none
          volumes_from: [data:rw]
        reader:
          image: alpine:local
          network_mode: none
          volumes_from: ['container:mountcheck-relay-1:ro']
        override:
          image: alpine:local
          network_mode: none
          volumes_from: ['container:mountcheck-relay-1:ro']
          volumes: [./volumes:/data:ro]
      """
    }
    let fixture = try MountFixture(project(recursion))
    defer { fixture.remove() }
    try fixture.succeeds(["create", "data"])
    try fixture.writeProject(project("enabled"))
    try fixture.succeeds(["create", "--no-recreate", "relay"])
    let source = try #require(
      try fixture.arguments("data").first { $0.hasSuffix("/records:/data") })
    #expect(try fixture.arguments("relay").contains(source))
    #expect(try fixture.actions() == ["create data", "create relay"])

    let result = try fixture.invoke(["create", "reader"])
    #expect(result.status == 1)
    #expect(
      result.error.contains("volumes.bind.recursive (\(recursion) on read-only mount '/data')"))
    #expect(try fixture.actions() == ["create data", "create relay"])

    try fixture.succeeds(["create", "override"])
    let arguments = try fixture.arguments("override")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--volume" ? $1 : nil }
    #expect(mounts.count == 2)
    #expect(mounts.contains { $0.hasSuffix("/volumes:/data:ro") })
    #expect(mounts.contains { $0.hasSuffix("/records:/control:ro") })
  }

  @Test func mountsShortTmpfsWithAnEmptyOptionList() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          tmpfs: ['/empty:', '/with-options:mode=0750,uid=1009,gid=1009,size=64k,nosuid']
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let arguments = try fixture.arguments("data")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--tmpfs" ? $1 : nil }
    #expect(mounts == ["/empty", "/with-options:mode=750,uid=1009,gid=1009,size=65536,nosuid"])
  }

  @Test(arguments: [
    "noatime,nodiratime,sync,dirsync",
    "noatime,atime,nodiratime,diratime,strictatime,nostrictatime,relatime,norelatime,sync,async",
    "strictatime,nr_inodes=64,nr_blocks=32",
  ])
  func forwardsServiceTmpfsOptions(_ options: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          tmpfs: ['/cache:\(options)', /cache-control]
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let arguments = try fixture.arguments("data")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--tmpfs" ? $1 : nil }
    #expect(mounts == ["/cache:\(options)", "/cache-control"])
  }

  @Test(arguments: ["unknown", "noatime=true", "nr_inodes="])
  func rejectsInvalidServiceTmpfsOptions(_ option: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          tmpfs: ['/cache:\(option)']
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1)
    #expect(result.error.contains("tmpfs"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("args-data").path))
  }

  @Test func usesExplicitRunVolumesOverFileResourcesAtTheSameTarget() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          configs:
            - {source: settings, target: etc/settings}
            - {source: retained, target: /retained}
          secrets: [token]
      configs:
        settings: {file: ./settings}
        retained: {content: retained}
      secrets:
        token: {file: ./token}
      """)
    defer { fixture.remove() }
    for file in ["settings", "token"] {
      try Data("synthetic".utf8).write(to: fixture.directory.appendingPathComponent(file))
    }
    try fixture.succeeds([
      "run", "--rm", "-T", "-v", "./records:/etc/settings:ro",
      "-v", "./volumes:/run/secrets/token:ro", "data", "true",
    ])
    let arguments = try fixture.arguments("run")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--volume" ? $1 : nil }
    #expect(mounts.count == 3)
    #expect(mounts.contains { $0.hasSuffix("/records:/etc/settings:ro") })
    #expect(mounts.contains { $0.hasSuffix("/volumes:/run/secrets/token:ro") })
    #expect(mounts.contains { $0.hasSuffix(":/retained:ro") })
  }

  @Test func fileMountsPreferVolumesThenSecretsThenConfigs() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [./records:/data:ro, ./volumes:/run/secrets/covered:ro]
          secrets:
            - {source: token, target: covered}
            - {source: token, target: /settings}
          configs:
            - {source: settings, target: data}
            - {source: settings, target: /settings}
            - {source: settings, target: /retained}
      configs:
        settings: {file: ./settings}
      secrets:
        token: {file: ./token}
      """)
    defer { fixture.remove() }
    for file in ["settings", "token"] {
      try Data(file.utf8).write(to: fixture.directory.appendingPathComponent(file))
    }
    try fixture.succeeds(["create"])
    let arguments = try fixture.arguments("data")
    let mounts = zip(arguments, arguments.dropFirst()).compactMap { $0 == "--volume" ? $1 : nil }
    #expect(mounts.count == 4)
    #expect(mounts.contains { $0.hasSuffix("/records:/data:ro") })
    #expect(mounts.contains { $0.hasSuffix("/volumes:/run/secrets/covered:ro") })
    #expect(
      try Data(contentsOf: fixture.fileBind("data", target: "/settings")) == Data("token".utf8))
    #expect(
      try Data(contentsOf: fixture.fileBind("data", target: "/retained")) == Data("settings".utf8))
  }

  @Test func rejectsConflictingConfiguredFileAndVolumeMounts() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          configs: [{source: settings, target: /data}]
          volumes: [./records:/data:ro]
      configs:
        settings: {content: synthetic}
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1 && result.error.contains("more than one mount targets '/data'"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("actions").path))
  }

  @Test func rejectsAnExplicitRunVolumeOverAnInlineConfig() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          configs: [settings]
      configs:
        settings: {content: synthetic}
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "run", "--rm", "-T", "-v", "./records:/settings:ro", "data", "true",
    ])
    #expect(result.status == 1 && result.error.contains("more than one mount targets '/settings'"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("args-run").path))
  }

  @Test(arguments: [false, true])
  func bindsAFileAndItsParentWithoutLosingTheDirectory(fileFirst: Bool) throws {
    let mounts = ["./pair:/tree", "./pair/token:/single:ro"]
    let ordered = fileFirst ? Array(mounts.reversed()) : mounts
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [\(ordered.joined(separator: ", "))]
          configs: [settings]
        reader:
          image: alpine:local
          network_mode: none
          volumes_from: [data:ro]
      configs:
        settings: {file: ./pair/settings}
      """)
    defer { fixture.remove() }
    let files = FileManager.default
    let pair = fixture.directory.appendingPathComponent("pair")
    try files.createDirectory(at: pair, withIntermediateDirectories: false)
    let source = pair.appendingPathComponent("token")
    try Data("first".utf8).write(to: source)
    try Data("config".utf8).write(to: pair.appendingPathComponent("settings"))
    try fixture.succeeds(["--dry-run", "create"])
    #expect(try files.attributesOfItem(atPath: source.path)[.referenceCount] as? Int == 1)
    try fixture.succeeds(["create", "data"])
    try fixture.succeeds(["create", "--no-recreate", "reader"])
    let mountsBefore = try ["data", "reader"].map { try fixture.fileBind($0, target: "/single") }
    for mounted in mountsBefore {
      #expect(
        mounted.deletingLastPathComponent().resolvingSymlinksInPath().path
          != pair.resolvingSymlinksInPath().path)
      #expect(try Data(contentsOf: mounted) == Data("first".utf8))
    }
    let settings = try fixture.fileBind("data", target: "/settings")
    #expect(
      settings.deletingLastPathComponent().resolvingSymlinksInPath().path
        != pair.resolvingSymlinksInPath().path)
    #expect(try files.attributesOfItem(atPath: source.path)[.referenceCount] as? Int == 1)
    try Data("replaced".utf8).write(to: source, options: .atomic)
    try fixture.succeeds(["create"])
    for service in ["data", "reader"] {
      let mount = try fixture.fileBind(service, target: "/single")
      #expect(try Data(contentsOf: mount) == Data("replaced".utf8))
    }
    try fixture.succeeds(["down"])
    #expect(try files.attributesOfItem(atPath: source.path)[.referenceCount] as? Int == 1)
    #expect(try Data(contentsOf: source) == Data("replaced".utf8))
    #expect(!files.fileExists(atPath: settings.path))
  }

  @Test func rejectsWritableFilesAlongsideTheirParentBeforeCreatingAGuest() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [./pair:/tree, ./pair/token:/single]
      """)
    defer { fixture.remove() }
    let pair = fixture.directory.appendingPathComponent("pair")
    try FileManager.default.createDirectory(at: pair, withIntermediateDirectories: false)
    let token = pair.appendingPathComponent("token")
    try Data("preserved".utf8).write(to: token)
    let result = try fixture.invoke(["create"])
    #expect(result.status != 0 && result.error.contains("writable file mount at '/single'"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("actions").path))
    #expect(try Data(contentsOf: token) == Data("preserved".utf8))
  }

  @Test func keepsLabelsOnAnAnonymousVolumeAcrossRecreationAndRenewal() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - type: volume
              target: /scratch
              volume:
                labels: [purpose=build-cache, expression=a=b, empty]
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["--dry-run", "create"])
    #expect(try fixture.volumes().isEmpty)
    try fixture.succeeds(["create"])
    let first = try #require(try fixture.volumes().only)
    let format = #"{{.Label "purpose"}} {{.Label "expression"}}"#
    #expect(try fixture.invoke(["volumes", "-q", "data"]).output.isEmpty)
    #expect(
      try fixture.invoke(["volumes", "--format", format]).output == "build-cache a=b\n")
    try fixture.succeeds(["create", "--force-recreate"])
    #expect(try fixture.volumes() == [first])
    try fixture.succeeds(["up", "--no-start", "-V"])
    let fresh = try #require(try fixture.volumes().filter { $0 != first }.only)
    #expect(try fixture.arguments("data").contains("type=volume,target=/scratch,source=\(fresh)"))
    let labels = try fixture.invoke(["volumes", "--format", "{{.Name}} " + format])
    #expect(
      Set(labels.output.split(separator: "\n").map(String.init)) == [
        "\(first) build-cache a=b", "\(fresh) build-cache a=b",
      ])
    try fixture.succeeds(["down", "-v"])
    #expect(try fixture.volumes() == [first])
  }

  @Test(arguments: ["com.docker.compose.project", "com.apple.container.resource.anonymous", "a=b"])
  func rejectsReservedAnonymousVolumeLabelsBeforeCreation(_ key: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [{type: volume, target: /scratch, volume: {labels: {'\(key)': change}}}]
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["create"])
    #expect(result.status != 0 && result.error.contains(key))
    #expect(try fixture.volumes().isEmpty)
  }

  @Test func runMountsUseLiteralNamesAndCreateBindSourcesRelativeToTheInvocation() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [./overridden:/scratch]
      volumes:
        direct: {}
      """)
    defer { fixture.remove() }
    let sub = fixture.directory.appendingPathComponent("sub")
    let files = FileManager.default
    try files.createDirectory(at: sub, withIntermediateDirectories: true)
    try files.moveItem(
      at: fixture.directory.appendingPathComponent("compose.yaml"),
      to: sub.appendingPathComponent("compose.yaml"))
    let run = [
      "-f", "sub/compose.yaml", "run", "--rm", "-T", "-v", "direct:/scratch:ro",
      "-v", "./out:/mnt", "-v", "rawdisk:/data", "data", "true",
    ]
    let out = fixture.directory.appendingPathComponent("out")
    let preview = try fixture.invoke(["--dry-run"] + run)
    #expect(preview.status == 1)
    #expect(preview.error.contains("interactive run is not supported in dry-run mode"))
    #expect(!files.fileExists(atPath: out.path))
    try fixture.succeeds(run)
    #expect(files.fileExists(atPath: out.path))
    #expect(!files.fileExists(atPath: sub.appendingPathComponent("out").path))
    #expect(!files.fileExists(atPath: sub.appendingPathComponent("overridden").path))
    let args = try fixture.arguments("run")
    #expect(args.contains("type=volume,target=/scratch,source=direct,readonly"))
    #expect(args.contains("type=volume,target=/data,source=rawdisk"))
    let bind = try #require(args.first { $0.hasSuffix(":/mnt") })
    let source = URL(fileURLWithPath: String(bind.dropLast(":/mnt".count)))
    #expect(source.resolvingSymlinksInPath().path == out.resolvingSymlinksInPath().path)
  }

  @Test(arguments: [0, 23], [false, true])
  func removesAnonymousRunVolumeAfterAppleFinishesAutomaticRemoval(
    _ code: Int, intermittentInventory: Bool
  ) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          healthcheck: {disable: true}
          volumes: [/scratch]
      """)
    defer { fixture.remove() }
    let inventoryFailure = fixture.directory.appendingPathComponent("fail-removal-inventory")
    if intermittentInventory { try Data().write(to: inventoryFailure) }
    let result = try fixture.invoke([
      "run", "--rm", "-T", "--name", "cleanup", "data", String(code),
    ])
    #expect(result.status == code, Comment(rawValue: result.error))
    #expect(!FileManager.default.fileExists(atPath: inventoryFailure.path))
    #expect(try fixture.volumes().isEmpty, Comment(rawValue: result.error))
    let actions = try fixture.actions()
    #expect(actions.count == 2)
    #expect(actions.last == actions.first?.replacingOccurrences(of: "create", with: "delete"))
  }

  @Test(
    arguments: [0, 23],
    [
      "transient", "unavailable", "in-use", "replacement", "volume-transient", "volume-reattached",
      "volume-unavailable",
    ])
  func preservesRunStatusWhenAnonymousVolumeInventoryFails(_ code: Int, mode: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          healthcheck: {disable: true}
          volumes: [/scratch]
      """)
    defer { fixture.remove() }
    let injection = fixture.directory.appendingPathComponent("volume-cleanup-failure")
    try Data(mode.utf8).write(to: injection)
    let result = try fixture.invoke([
      "run", "--rm", "-T", "--name", "cleanup", "data", String(code),
    ])
    #expect(result.status == code, Comment(rawValue: result.error))
    #expect(!result.error.contains("automatic removal"), Comment(rawValue: result.error))
    let failedInventory = fixture.directory.appendingPathComponent("volume-cleanup-failed")
    #expect(FileManager.default.fileExists(atPath: failedInventory.path))
    let actions = try fixture.actions()
    let creation = try #require(actions.first)
    let volume = try #require(creation.split(separator: " ").last.map(String.init))
    if mode == "transient" || mode == "volume-transient" {
      #expect(try fixture.volumes().isEmpty, Comment(rawValue: result.error))
      #expect(actions == [creation, "volume delete \(volume)"])
    } else {
      #expect(try fixture.volumes() == [volume], Comment(rawValue: result.error))
      #expect(actions == [creation])
      if mode == "unavailable" || mode == "volume-unavailable" {
        #expect(result.error.contains("cannot check anonymous volumes for removal"))
      }
    }
  }

  @Test(arguments: ["original", "replacement"])
  func failedInitRemovesOnlyItsOwnAnonymousVolume(_ owner: String) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          pre_start:
            - command: [init-volume, \(owner)]
              volumes: [{type: volume, target: /scratch, volume: {nocopy: true}}]
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["up", "-d"])
    try #require(result.status == 23, Comment(rawValue: result.error))
    let args = try fixture.arguments("run")
    let runner = try #require(args.first { $0.hasPrefix("cc-init-") })
    let created = try Value.parseJSON(
      String(contentsOf: fixture.directory.appendingPathComponent("init-volume"), encoding: .utf8))
    let runID = try #require(created["configuration"]["labels"][Label.runID].string)
    let name = try #require(created["id"].string)
    #expect(runner == "cc-init-" + runID)
    #expect(args.contains("\(Label.runID)=\(runID)"))
    #expect(try fixture.volumes() == (owner == "original" ? [] : [name]))
  }

  @Test(arguments: [0, 23, 143])
  func attachedRunWaitsForOwnedAutomaticRemovalWithoutAnAnonymousVolume(_ code: Int) throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          configs: [settings]
      configs:
        settings: {content: fixture-config}
      """)
    defer { fixture.remove() }
    for _ in 0..<2 {
      let result = try fixture.invoke([
        "run", "--rm", "-T", "--name", "cleanup", "data", String(code),
      ])
      #expect(result.status == code)
      #expect(result.output == "guest output\n")
      let after = try fixture.invoke(["ps", "-a", "-q"])
      #expect(after.status == 0)
      #expect(after.output.isEmpty)
      let staged = try fixture.fileBind("run", target: "/settings")
      #expect(!FileManager.default.fileExists(atPath: staged.path))
    }
  }

  @Test func replacementOfAutoRemovedRunSurvives() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          configs: [settings]
      configs:
        settings: {content: fixture-config}
      """)
    defer { fixture.remove() }
    try Data().write(to: fixture.directory.appendingPathComponent("replace-after-removal"))
    let result = try fixture.invoke(["run", "--rm", "-T", "--name", "cleanup", "data", "23"])
    #expect(result.status == 23)
    #expect(result.output == "guest output\n")
    let after = try fixture.invoke([
      "ps", "-a", "--format", #"{{.Name}} {{.Label "fixture.owner"}}"#,
    ])
    #expect(after.status == 0)
    #expect(after.output == "cleanup replacement\n")
    let staged = try fixture.fileBind("run", target: "/settings")
    #expect(try String(contentsOf: staged, encoding: .utf8) == "replacement")
  }

  @Test func sharesNamedHostDirectoriesAndForgetsOnlyTheirRegistrationOnDownV() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [shared:/data]
        reader:
          image: alpine:local
          network_mode: none
          volumes_from: [data:ro]
        other:
          image: alpine:local
          network_mode: none
          volumes:
            - {type: volume, source: shared, target: /child, volume: {subpath: child}}
      volumes:
        shared:
          driver: local
          labels: {purpose: example}
          driver_opts: {type: none, o: bind, device: ./files}
      """)
    defer { fixture.remove() }
    let path = fixture.directory.appendingPathComponent("files").resolvingSymlinksInPath()
    let child = path.appendingPathComponent("child")
    let failed = try fixture.invoke(["create"])
    #expect(failed.status != 0 && failed.error.contains("bind source"))
    #expect(try fixture.volumes().isEmpty)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try fixture.succeeds(["--dry-run", "create"])
    #expect(try fixture.invoke(["volumes", "-q"]).output.isEmpty)
    try fixture.succeeds(["create"])
    #expect(try fixture.arguments("data").contains(path.path + ":/data"))
    #expect(try fixture.arguments("reader").contains(path.path + ":/data:ro"))
    #expect(try fixture.arguments("other").contains(child.path + ":/child"))
    #expect(try fixture.volumes().isEmpty)
    try fixture.succeeds(["create"])
    #expect(try fixture.actions().count == 3)
    for service in ["data", "reader", "other"] {
      #expect(try fixture.invoke(["volumes", "-q", service]).output.isEmpty)
      try fixture.setRunning(service, true)
      #expect(try fixture.invoke(["volumes", "-q", service]).output == "mountcheck_shared\n")
      let format = "{{.LocalVolumes}} {{.Mounts}}"
      #expect(
        try fixture.invoke(["ps", "-a", "--format", format, service]).output
          == "1 mountcheck_sha\u{2026}\n")
      #expect(
        try fixture.invoke(["ps", "-a", "--no-trunc", "--format", format, service]).output
          == "1 mountcheck_shared\n")
      try fixture.setRunning(service, false)
    }
    let listing = try fixture.invoke([
      "volumes", "--format", "{{.Driver}} {{.Label \"purpose\"}} {{.Mountpoint}}",
    ])
    #expect(listing.output == "local example \(path.path)\n")
    try fixture.succeeds(["down"])
    #expect(
      try fixture.invoke(["-p", "mountcheck", "volumes", "-q"]).output == "mountcheck_shared\n")
    try fixture.succeeds(["-p", "mountcheck", "down", "-v"])
    #expect(try fixture.invoke(["volumes", "-q"]).output.isEmpty)
    #expect(FileManager.default.fileExists(atPath: child.path))
  }

  @Test(arguments: [
    ("type: nfs, o: addr=127.0.0.1, device: ':/path'", "unsupported driver_opts"),
    ("type: none, o: bind", "device"),
    ("type: none, o: 'bind,hidden', device: .", "hidden"),
    ("type: none, o: 'bind,rw,ro', device: .", "ro"),
  ])
  func refusesUnsupportedLocalDriversBeforeCreatingADisk(options: String, diagnostic: String) throws
  {
    let fixture = try MountFixture(
      """
      services:
        data: {image: 'alpine:local', network_mode: none, volumes: [shared:/data]}
      volumes:
        shared: {driver: local, driver_opts: {\(options)}}
      """)
    defer { fixture.remove() }
    let result = try fixture.invoke(["create"])
    #expect(
      result.status != 0 && result.error.contains(diagnostic), Comment(rawValue: result.error))
    #expect(try fixture.volumes().isEmpty)
  }

  @Test func refusesNamedBindSubpathsOutsideTheirSource() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [{type: volume, source: shared, target: /guest, volume: {subpath: escape}}]
      volumes:
        shared: {driver: local, driver_opts: {type: none, o: bind, device: ./files}}
      """)
    defer { fixture.remove() }
    let files = fixture.directory.appendingPathComponent("files")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: files.appendingPathComponent("escape"), withDestinationURL: fixture.directory)
    let result = try fixture.invoke(["create"])
    #expect(result.status != 0 && result.error.contains("subpath"))
    #expect(try fixture.volumes().isEmpty)
  }

  @Test func createsOneAnonymousVolumeForANestedChainAndRemovesItOnDown() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [{type: volume, target: /scratch, read_only: true}]
        relay:
          image: alpine:local
          network_mode: none
          volumes_from: [data:ro]
        app:
          image: alpine:local
          network_mode: none
          volumes_from: [relay:rw]
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let names = try fixture.volumes()
    try #require(names.count == 1)
    let expected = "type=volume,target=/scratch,source=\(names[0]),readonly"
    for service in ["data", "relay", "app"] {
      #expect(try fixture.arguments(service).contains(expected))
    }
    let first = try fixture.actions()
    #expect(first == ["volume create \(names[0])", "create data", "create relay", "create app"])
    try fixture.succeeds(["create"])
    #expect(try fixture.actions() == first)
    try fixture.succeeds(["down", "-v"])
    #expect(try fixture.volumes().isEmpty)
  }

  @Test func renewsOneAnonymousVolumeAcrossAllConsumersAndRefusesPartialRotation() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [{type: volume, target: /scratch, read_only: true}]
        relay:
          image: alpine:local
          network_mode: none
          volumes_from: [data]
        app:
          image: alpine:local
          network_mode: none
          volumes_from: [relay]
        sibling:
          image: alpine:local
          network_mode: none
          volumes_from: [data]
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let original = try #require(try fixture.volumes().only)
    let initial = try fixture.actions()
    try fixture.succeeds(["--dry-run", "up", "--no-start", "-V"])
    #expect(try fixture.actions() == initial)
    #expect(try fixture.volumes() == [original])

    try fixture.succeeds(["up", "--no-start", "-V", "app"])
    #expect(try fixture.volumes() == [original])
    #expect(try fixture.actions().dropFirst(initial.count) == ["delete app", "create app"])
    let beforeRefusal = try fixture.actions()
    let refused = try fixture.invoke(["up", "--no-start", "-V", "data"])
    #expect(refused.status != 0)
    #expect(refused.error.contains("would keep using it"))
    #expect(try fixture.actions() == beforeRefusal)

    try fixture.succeeds(["up", "--no-start", "-V"])
    let fresh = try #require(try fixture.volumes().filter { $0 != original }.only)
    for service in ["data", "relay", "app", "sibling"] {
      #expect(
        try fixture.arguments(service).contains(
          "type=volume,target=/scratch,source=\(fresh),readonly"))
    }
    let afterRenewal = try fixture.actions()
    try fixture.succeeds(["create"])
    #expect(try fixture.actions() == afterRenewal)
    try fixture.succeeds(["down", "-v"])
    #expect(try fixture.volumes() == [original])
  }

  @Test func retainsPreviousVolumeOnFailedRenewalAndReusesAttachedReplacementOnRetry() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [{type: volume, target: /scratch, read_only: true}]
        app:
          image: alpine:local
          network_mode: none
          volumes_from: [data]
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let prior = try #require(try fixture.volumes().only)
    let volumeFailure = fixture.directory.appendingPathComponent("reject-volume-create")
    try Data().write(to: volumeFailure)
    let before = try fixture.actions()
    #expect(try fixture.invoke(["up", "--no-start", "-V"]).status == 43)
    #expect(try fixture.actions() == before)
    #expect(try fixture.volumes() == [prior])
    try FileManager.default.removeItem(at: volumeFailure)

    let consumerFailure = fixture.directory.appendingPathComponent("reject-create-app")
    try Data().write(to: consumerFailure)
    #expect(try fixture.invoke(["up", "--no-start", "-V"]).status == 42)
    let fresh = try #require(try fixture.volumes().filter { $0 != prior }.only)
    #expect(
      try fixture.arguments("data").contains("type=volume,target=/scratch,source=\(fresh),readonly")
    )
    try FileManager.default.removeItem(at: consumerFailure)
    try fixture.succeeds(["create"])
    #expect(
      try fixture.arguments("app").contains("type=volume,target=/scratch,source=\(fresh),readonly"))
    #expect(try Set(fixture.volumes()) == [prior, fresh])
  }

  @Test func isolatedCopiesFollowPlannedAndObservedSourcesWithoutSharingTheirDirectories() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          configs: [settings]
          secrets: [{source: token, mode: '0640'}]
        relay:
          image: alpine:local
          network_mode: none
          volumes_from: [data:ro]
        app:
          image: alpine:local
          network_mode: none
          volumes_from: [relay:rw]
      configs:
        settings: {content: config-proof}
      secrets:
        token: {file: ./token}
      """)
    defer { fixture.remove() }
    let original = Data([0, 1, 2, 255])
    let changed = Data([3, 4, 5, 128])
    let source = fixture.directory.appendingPathComponent("token")
    try original.write(to: source)
    try fixture.succeeds(["--dry-run", "create"])
    let privateRoot = fixture.directory.appendingPathComponent(
      "Library/Application Support/container-compose/files")
    #expect(!FileManager.default.fileExists(atPath: privateRoot.path))
    try fixture.succeeds(["create"])
    let services = ["data", "relay", "app"]
    let copies = try services.map { try fixture.fileBind($0, target: "/run/secrets/token") }
    let configurations = try services.map { try fixture.fileBind($0, target: "/settings") }
    #expect(Set(copies.map { $0.deletingLastPathComponent() }).count == services.count)
    for file in copies + configurations {
      let directory = file.deletingLastPathComponent()
      #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["contents"])
    }
    for file in copies {
      #expect(try Data(contentsOf: file) == original)
      #expect(
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
          == 0o440)
    }
    for file in configurations {
      #expect(try String(contentsOf: file, encoding: .utf8) == "config-proof")
    }
    let initial = try fixture.actions()
    try fixture.succeeds(["create"])
    #expect(try fixture.actions() == initial)

    try changed.write(to: source)
    try fixture.succeeds(["create", "data"])
    #expect(try Data(contentsOf: copies[0]) == changed)
    #expect(try Data(contentsOf: copies[1]) == original)
    #expect(try Data(contentsOf: copies[2]) == original)
    try fixture.succeeds(["up", "--no-start", "--no-deps", "--force-recreate", "relay"])
    try fixture.succeeds(["up", "--no-start", "--no-deps", "--force-recreate", "app"])
    for file in copies {
      #expect(try Data(contentsOf: file) == changed)
    }
    try original.write(to: source)
    try fixture.succeeds(["create"])
    for file in copies {
      #expect(try Data(contentsOf: file) == original)
    }
    try fixture.succeeds(["down"])
    for file in copies + configurations {
      #expect(!FileManager.default.fileExists(atPath: file.path))
    }
  }

  @Test func rejectsInheritingAnOrdinaryBindOfThePrivateDirectory() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes:
            - './Library/Application Support/container-compose:/private-data'
        app:
          image: alpine:local
          network_mode: none
          volumes_from: [data]
      """)
    defer { fixture.remove() }
    try FileManager.default.createDirectory(
      at: fixture.directory.appendingPathComponent("Library/Application Support/container-compose"),
      withIntermediateDirectories: true)
    let result = try fixture.invoke(["create"])
    #expect(result.status == 1)
    #expect(
      result.error.contains(
        "service app: volumes_from bind source at '/private-data' overlaps the private Compose runtime directory"
      ))
    #expect(!result.error.contains("Apple container 1.8 does not support"))
    #expect(!result.error.contains("Library/Application Support/container-compose"))
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("actions").path))
  }

  @Test(arguments: [true, false])
  func reportsWhyAnObservedBindCannotBeInherited(_ isPrivate: Bool) throws {
    let path =
      isPrivate
      ? "Library/Application Support/container-compose/private-fixture" : "missing-fixture"
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: ['./\(path):/data:ro']
        app:
          image: alpine:local
          network_mode: none
          volumes_from: ['container:mountcheck-data-1:ro']
      """)
    defer { fixture.remove() }
    let files = FileManager.default
    let source = fixture.directory.appendingPathComponent(path)
    try files.createDirectory(at: source, withIntermediateDirectories: true)
    try fixture.succeeds(["create", "data"])
    if !isPrivate { try files.removeItem(at: source) }

    let result = try fixture.invoke(["create", "app"])
    #expect(result.status == 1)
    let message =
      isPrivate
      ? "service app: volumes_from bind source at '/data' overlaps the private Compose runtime directory"
      : "service app: volumes_from bind source at '/data' is unavailable on the host"
    #expect(result.error.contains(message))
    #expect(!result.error.contains("Apple container 1.8 does not support"))
    #expect(!result.error.contains(path))
    #expect(try fixture.actions() == ["create data"])
  }

  @Test func cleansUpTheNewVolumeWhenItsSourceContainerCannotBeCreated() throws {
    let fixture = try MountFixture(
      """
      services:
        data:
          image: alpine:local
          network_mode: none
          volumes: [/scratch]
        app:
          image: alpine:local
          network_mode: none
          volumes_from: [data]
      """)
    defer { fixture.remove() }
    try Data().write(to: fixture.directory.appendingPathComponent("reject-create"))
    let result = try fixture.invoke(["create"])
    #expect(result.status == 42)
    #expect(try fixture.volumes().isEmpty)
    let actions = try fixture.actions()
    try #require(actions.count == 3)
    #expect(actions[0].hasPrefix("volume create "))
    #expect(actions[1] == "create data")
    #expect(actions[2].hasPrefix("volume delete "))
  }

  @Test func refreshesAFileBackedSecretSnapshotWhenItsSourceChanges() throws {
    let fixture = try MountFixture(
      """
      services:
        app:
          image: alpine:local
          network_mode: none
          secrets: [{source: token, mode: '0640'}]
      secrets:
        token: {file: ./token}
      """)
    defer { fixture.remove() }
    let token = fixture.directory.appendingPathComponent("token")
    let original = Data([0, 1, 2, 255])
    let updated = Data([3, 4, 5, 128])
    try original.write(to: token)
    let manager = FileManager.default
    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
    try fixture.succeeds(["create"])
    let bind = try #require(
      try fixture.arguments("app").first { $0.hasSuffix(":/run/secrets/token:ro") })
    let snapshot = String(bind.dropLast(":/run/secrets/token:ro".count))
    #expect(snapshot != token.path)
    #expect(try Data(contentsOf: URL(fileURLWithPath: snapshot)) == original)
    #expect(try (manager.attributesOfItem(atPath: snapshot)[.posixPermissions] as? Int) == 0o440)
    #expect(try (manager.attributesOfItem(atPath: token.path)[.posixPermissions] as? Int) == 0o600)
    try fixture.succeeds(["create"])
    #expect(try fixture.actions() == ["create app"])
    try updated.write(to: token)
    try fixture.succeeds(["create"])
    #expect(try fixture.actions() == ["create app", "delete app", "create app"])
    #expect(try Data(contentsOf: URL(fileURLWithPath: snapshot)) == updated)
  }

  @Test func replacesDisposableNamedVolumesAfterRemovingEverySelectedConsumerOnce() throws {
    func project(revision: String) -> String {
      """
      services:
        first: {image: 'alpine:local', network_mode: none, volumes: [data:/data, cache:/cache]}
        second: {image: 'alpine:local', network_mode: none, volumes: [data:/read:ro]}
        third: {image: 'alpine:local', network_mode: none, volumes: [cache:/read:ro]}
        independent: {image: 'alpine:local', network_mode: none}
      volumes:
        data: {x-disposable: true, labels: {revision: '\(revision)'}}
        cache: {x-disposable: true, labels: {revision: '\(revision)'}}
      """
    }
    let fixture = try MountFixture(project(revision: "old"))
    defer { fixture.remove() }
    let command = ["create", "first", "second", "third"]
    try fixture.succeeds(["create"])
    let volumes = ["mountcheck_cache", "mountcheck_data"]
    let contents = try volumes.map { try fixture.seedVolumeData($0) }
    let before = try fixture.actions()
    try fixture.writeProject(project(revision: "new"))
    try fixture.succeeds(command)

    var actions = Array(try fixture.actions().dropFirst(before.count))
    #expect(Set(actions.prefix(3)) == ["delete first", "delete second", "delete third"])
    #expect(Set(actions.suffix(3)) == ["create first", "create second", "create third"])
    let volumeActions = Array(actions.dropFirst(3).dropLast(3))
    #expect(volumeActions.count == 4)
    for volume in volumes {
      let remove = try #require(volumeActions.firstIndex(of: "volume delete \(volume)"))
      let create = try #require(volumeActions.firstIndex(of: "volume create \(volume)"))
      #expect(remove < create)
    }
    for path in contents {
      #expect(!FileManager.default.fileExists(atPath: path.path))
    }
    try fixture.expectVolumeRevisions("mountcheck_cache new\nmountcheck_data new\n")

    actions = try fixture.actions()
    try fixture.succeeds(command)
    #expect(try fixture.actions() == actions)
  }

  @Test func preservesNamedVolumeWhenOnlyExtensionsChange() throws {
    let fixture = try MountFixture(
      namedVolumeProject("labels: {revision: old}, x-disposable: true"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    for extensions in ["x-disposable: false", "x-disposable: true, x-owner: team", "x-owner: team"]
    {
      try fixture.writeProject(namedVolumeProject("labels: {revision: old}, \(extensions)"))
      try fixture.succeeds(["create"])
      #expect(try fixture.actions() == before)
      #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    }
  }

  @Test func replacesChangedNamedVolumeWithExplicitConsent() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let initial = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}"))
    let command = ["up", "--no-start"]
    _ = try fixture.invoke(command)
    #expect(try fixture.volumeActions(after: initial).isEmpty)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    let before = try fixture.actions()
    try fixture.succeeds(command + ["--yes"])
    #expect(
      Array(try fixture.actions().dropFirst(before.count)) == [
        "delete app", "volume delete mountcheck_data", "volume create mountcheck_data",
        "create app",
      ])
    #expect(!FileManager.default.fileExists(atPath: contents.path))
    try fixture.expectVolumeRevisions("mountcheck_data new\n")
  }

  @Test(arguments: [true, false])
  func cancelsVolumeReplacementBeforeAnAnswerCanApproveDeletion(_ lateAnswer: Bool) throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}"))

    let status = try fixture.interruptVolumePrompt(lateAnswer: lateAnswer)
    #expect(status == 130)
    #expect(try fixture.actions() == before)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test(arguments: ["false", "'true'", "[true]", #""${DISPOSABLE:-true}""#])
  func preservesChangedNamedVolumeWithoutBooleanConsent(_ disposable: String) throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(
      namedVolumeProject("labels: {revision: new}, x-disposable: \(disposable)"))
    _ = try fixture.invoke(["create"])
    #expect(try fixture.volumeActions(after: before).isEmpty)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func preservesChangedDisposableNamedVolumeWithNoRecreate() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}, x-disposable: true"))
    _ = try fixture.invoke(["up", "--no-start", "--no-recreate"])
    #expect(try fixture.actions() == before)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func honorsExplicitVolumeConsentWithNoRecreate() throws {
    let fixture = try MountFixture(
      """
      services:
        app: {image: 'alpine:local', network_mode: none, volumes: [data:/data]}
        independent: {image: 'alpine:local', network_mode: none}
      volumes:
        data: {labels: {revision: old}, x-disposable: true}
      """)
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(
      """
      services:
        app: {image: 'alpine:local', network_mode: none, volumes: [data:/data]}
        independent: {image: 'alpine:new', network_mode: none}
      volumes:
        data: {labels: {revision: new}, x-disposable: true}
      """)
    try fixture.succeeds(["up", "--no-start", "--no-recreate", "--yes"])
    #expect(
      Array(try fixture.actions().dropFirst(before.count)) == [
        "delete app", "volume delete mountcheck_data", "volume create mountcheck_data",
        "create app",
      ])
    #expect(!FileManager.default.fileExists(atPath: contents.path))
    #expect(try fixture.arguments("independent").contains("alpine:local"))
    try fixture.expectVolumeRevisions("mountcheck_data new\n")
  }

  @Test func preservesChangedDisposableNamedVolumeWithoutARecordedHash() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let location = fixture.directory.appendingPathComponent("volumes/mountcheck_data.json")
    var record = try Value.parseJSON(String(contentsOf: location, encoding: .utf8))
    var labels = record["configuration"]["labels"].object
    try #require(labels.removeValue(forKey: Label.hash) != nil)
    record["configuration"]["labels"] = .object(labels)
    try record.json().write(to: location, atomically: true, encoding: .utf8)
    let before = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}, x-disposable: true"))
    try fixture.succeeds(["create", "--yes"])
    #expect(try fixture.volumeActions(after: before).isEmpty)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func preservesExternalDisposableNamedVolumeWithExplicitConsent() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(
      namedVolumeProject("name: mountcheck_data, external: true, x-disposable: true"))
    try fixture.succeeds(["create", "--yes"])
    #expect(try fixture.volumeActions(after: before).isEmpty)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func preservesVolumeDataWhenTheRecordedHashIsMalformed() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let location = fixture.directory.appendingPathComponent("volumes/mountcheck_data.json")
    var record = try Value.parseJSON(String(contentsOf: location, encoding: .utf8))
    record["configuration"]["labels"][Label.hash] = "invalid"
    try record.json().write(to: location, atomically: true, encoding: .utf8)
    let before = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}, x-disposable: true"))

    let result = try fixture.invoke(["up", "--no-start", "--yes"])
    #expect(result.status != 0)
    #expect(try fixture.actions() == before)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func preservesVolumeDataWhenOnlyTheRecordedHashDiffers() throws {
    let fixture = try MountFixture(
      namedVolumeProject("labels: {revision: old}, x-disposable: true"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let location = fixture.directory.appendingPathComponent("volumes/mountcheck_data.json")
    var record = try Value.parseJSON(String(contentsOf: location, encoding: .utf8))
    let staleHash = Value.string(String(repeating: "0", count: 64))
    try #require(record["configuration"]["labels"][Label.hash] != staleHash)
    record["configuration"]["labels"][Label.hash] = staleHash
    try record.json().write(to: location, atomically: true, encoding: .utf8)
    let before = try fixture.actions()

    try fixture.succeeds(["up", "--no-start", "--yes"])
    #expect(try fixture.actions() == before)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func preservesDisposableNamedVolumeHeldOutsideTheSelectionWithExplicitConsent() throws {
    let fixture = try MountFixture(
      namedVolumeProject("labels: {revision: old}", includeReader: true))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(
      namedVolumeProject("labels: {revision: new}, x-disposable: true", includeReader: true))
    _ = try fixture.invoke(["create", "--yes", "app"])
    #expect(try fixture.volumeActions(after: before).isEmpty)
    #expect(!((try fixture.actions()).dropFirst(before.count).contains("delete reader")))
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  @Test func preservesTheOldVolumeWhenRenamingADisposableNamedVolume() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(
      namedVolumeProject("name: renamed_disk, labels: {revision: new}, x-disposable: true"))
    try fixture.succeeds(["create"])
    let changes = Array(try fixture.actions().dropFirst(before.count))
    #expect(!changes.contains { $0.hasPrefix("volume delete ") })
    #expect(changes.contains("volume create renamed_disk"))
    #expect(try fixture.arguments("app").contains("type=volume,target=/data,source=renamed_disk"))
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\nrenamed_disk new\n")
  }

  @Test func changesNamedBindSourceOnlyAfterAllConsumersAreSelected() throws {
    func project(_ device: String) -> String {
      namedVolumeProject(
        "driver: local, driver_opts: {type: none, o: bind, device: ./\(device)}",
        includeReader: true)
    }
    let fixture = try MountFixture(project("old"))
    defer { fixture.remove() }
    let old = fixture.directory.appendingPathComponent("old").resolvingSymlinksInPath()
    let new = fixture.directory.appendingPathComponent("new").resolvingSymlinksInPath()
    for directory in [old, new] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      try Data(directory.lastPathComponent.utf8).write(to: directory.appendingPathComponent("data"))
    }
    try fixture.succeeds(["create"])
    let before = try fixture.actions()
    try fixture.writeProject(project("new"))

    let command = ["up", "--no-start", "--yes"]
    let isolated = try fixture.invoke(command + ["app"])
    #expect(isolated.status != 0)
    #expect(try fixture.actions() == before)
    let listing = ["volumes", "--format", "{{.Mountpoint}}"]
    #expect(try fixture.invoke(listing).output == old.path + "\n")
    try fixture.succeeds(command)

    #expect(try fixture.invoke(listing).output == new.path + "\n")
    #expect(try fixture.arguments("app").contains(new.path + ":/data"))
    #expect(try fixture.arguments("reader").contains(new.path + ":/data:ro"))
    #expect(try fixture.volumes().isEmpty)
    for directory in [old, new] {
      #expect(
        try Data(contentsOf: directory.appendingPathComponent("data"))
          == Data(directory.lastPathComponent.utf8))
    }
  }

  @Test func retriesFailedNamedVolumeReplacementWithoutDeletingTheUnattemptedVolume() throws {
    func project(_ revision: String) -> String {
      """
      services:
        app: {image: 'alpine:local', network_mode: none, volumes: [cache:/cache, data:/data]}
      volumes:
        cache: {labels: {revision: \(revision)}}
        data: {labels: {revision: \(revision)}}
      """
    }
    let fixture = try MountFixture(project("old"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let cache = try fixture.seedVolumeData("mountcheck_cache")
    let data = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    let rejection = fixture.directory.appendingPathComponent("reject-volume-create")
    try Data().write(to: rejection)
    try fixture.writeProject(project("new"))

    let command = ["up", "--no-start", "--yes"]
    let failed = try fixture.invoke(command)
    #expect(failed.status == 43, Comment(rawValue: failed.error))
    #expect(
      Array(try fixture.actions().dropFirst(before.count)) == [
        "delete app", "volume delete mountcheck_cache",
      ])
    #expect(!FileManager.default.fileExists(atPath: cache.path))
    #expect(try Data(contentsOf: data) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")

    try FileManager.default.removeItem(at: rejection)
    try fixture.succeeds(command)
    try fixture.expectVolumeRevisions("mountcheck_cache new\nmountcheck_data new\n")
    let mounts = try fixture.arguments("app")
    #expect(mounts.contains("type=volume,target=/cache,source=mountcheck_cache"))
    #expect(mounts.contains("type=volume,target=/data,source=mountcheck_data"))
    let recovered = try fixture.actions()
    try fixture.succeeds(command)
    #expect(try fixture.actions() == recovered)
  }

  @Test func preservesASameNameReplacementVolumeThatWasNeverApprovedForRemoval() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let location = fixture.directory.appendingPathComponent("volumes/mountcheck_data.json")
    var replacement = try Value.parseJSON(String(contentsOf: location, encoding: .utf8))
    replacement["configuration"]["creationDate"] = 2
    let queued = fixture.directory.appendingPathComponent("replacement-volumes")
    try FileManager.default.createDirectory(at: queued, withIntermediateDirectories: false)
    let queuedRecord = queued.appendingPathComponent(location.lastPathComponent)
    try replacement.json().write(to: queuedRecord, atomically: true, encoding: .utf8)
    let before = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}, x-disposable: true"))
    _ = try fixture.invoke(["create", "--yes"])
    #expect(!FileManager.default.fileExists(atPath: queuedRecord.path))
    #expect(Array(try fixture.actions().dropFirst(before.count)) == ["delete app"])
    #expect(try Value.parseJSON(String(contentsOf: location, encoding: .utf8)) == replacement)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
  }

  @Test func previewsDisposableNamedVolumeReplacementWithoutMutatingData() throws {
    let fixture = try MountFixture(namedVolumeProject("labels: {revision: old}"))
    defer { fixture.remove() }
    try fixture.succeeds(["create"])
    let contents = try fixture.seedVolumeData("mountcheck_data")
    let before = try fixture.actions()
    try fixture.writeProject(namedVolumeProject("labels: {revision: new}, x-disposable: true"))
    let result = try fixture.invoke(["--dry-run", "up", "--no-start"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let preview = result.error.split(whereSeparator: \.isNewline)
    let commands = [
      "container delete mountcheck-app-1", "container volume delete mountcheck_data",
      "container volume create mountcheck_data", "container create mountcheck-app-1",
    ]
    let positions = try commands.map { command in
      try #require(preview.firstIndex { $0.contains(command) }, Comment(rawValue: result.error))
    }
    #expect(positions == positions.sorted())
    #expect(try fixture.actions() == before)
    #expect(try Data(contentsOf: contents) == Data("preserved".utf8))
    try fixture.expectVolumeRevisions("mountcheck_data old\n")
  }

  private func namedVolumeProject(_ attributes: String, includeReader: Bool = false) -> String {
    let reader = "  reader: {image: 'alpine:local', network_mode: none, volumes: [data:/data:ro]}"
    return """
      services:
        app: {image: 'alpine:local', network_mode: none, volumes: [data:/data]}
      \(includeReader ? reader : "")
      volumes:
        data: {\(attributes)}
      """
  }
}

private struct MountFixture {
  let directory: URL
  let binary: URL

  init(_ yaml: String) throws {
    binary = try composeExecutable()
    let files = FileManager.default
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    for entry in ["records", "volumes"] {
      try files.createDirectory(
        at: directory.appendingPathComponent(entry), withIntermediateDirectories: true)
    }
    try writeProject(yaml)
    let executable = directory.appendingPathComponent("container")
    try Self.stub.write(to: executable, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func writeProject(_ yaml: String) throws {
    try ("name: mountcheck\n" + yaml + "\n").write(
      to: directory.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
  }

  func seedVolumeData(_ name: String) throws -> URL {
    let location = directory.appendingPathComponent("volume-data-\(name)")
    try Data("preserved".utf8).write(to: location)
    return location
  }

  func expectVolumeRevisions(_ expected: String) throws {
    let result = try invoke(["volumes", "--format", #"{{.Name}} {{.Label "revision"}}"#])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output == expected)
  }

  private func process(_ arguments: [String]) -> Process {
    let child = Process()
    child.executableURL = binary
    child.currentDirectoryURL = directory
    child.arguments = arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]
    return child
  }

  func interruptVolumePrompt(lateAnswer: Bool) throws -> Int32 {
    let child = process(["--progress", "plain", "up", "--no-attach", "app"])
    let input = Pipe()
    child.standardInput = input.fileHandleForReading
    child.standardOutput = FileHandle.nullDevice
    let diagnostics = directory.appendingPathComponent("prompt-diagnostics")
    try Data().write(to: diagnostics)
    let stderr = try FileHandle(forWritingTo: diagnostics)
    defer { try? stderr.close() }
    child.standardError = stderr
    let finished = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in finished.signal() }
    try child.run()
    defer {
      if child.isRunning {
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
      }
    }
    func waitFor(_ line: String) throws {
      let poll = DispatchSemaphore(value: 0)
      let deadline = DispatchTime.now() + .seconds(10)
      repeat {
        if try String(contentsOf: diagnostics, encoding: .utf8).contains(line) { return }
        _ = poll.wait(timeout: .now() + .milliseconds(20))
      } while child.isRunning && DispatchTime.now() < deadline
      let output = try String(contentsOf: diagnostics, encoding: .utf8)
      try #require(output.contains(line), Comment(rawValue: output))
    }
    try waitFor("Recreate it? All data in the volume will be lost.")
    try #require(kill(child.processIdentifier, SIGTERM) == 0)
    try waitFor("Gracefully Stopping")
    if lateAnswer {
      try input.fileHandleForWriting.write(contentsOf: Data("yes\n".utf8))
      try input.fileHandleForWriting.close()
    }
    try #require(finished.wait(timeout: .now() + .seconds(10)) == .success)
    return child.terminationStatus
  }

  func invoke(_ arguments: [String]) throws -> (status: Int32, error: String, output: String) {
    let child = process(arguments)
    child.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    child.standardOutput = stdout
    let stderr = Pipe()
    child.standardError = stderr
    try child.run()
    let error = stderr.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    return (
      child.terminationStatus, String(decoding: error, as: UTF8.self),
      String(decoding: output, as: UTF8.self)
    )
  }

  func succeeds(_ arguments: [String]) throws {
    let result = try invoke(arguments)
    try #require(result.status == 0, Comment(rawValue: result.error))
  }

  func actions() throws -> [String] {
    try String(contentsOf: directory.appendingPathComponent("actions"), encoding: .utf8)
      .split(whereSeparator: \.isNewline).map(String.init)
  }

  func volumeActions(after initial: [String]) throws -> [String] {
    try actions().dropFirst(initial.count).filter { $0.hasPrefix("volume ") }
  }

  func arguments(_ service: String) throws -> [String] {
    try Data(contentsOf: directory.appendingPathComponent("args-\(service)"))
      .split(separator: 0, omittingEmptySubsequences: false).dropLast().map {
        String(decoding: $0, as: UTF8.self)
      }
  }

  func setRunning(_ service: String, _ running: Bool) throws {
    let path = directory.appendingPathComponent("records/mountcheck-\(service)-1.json")
    var record = try JSONDecoder().decode(Value.self, from: Data(contentsOf: path))
    record["status"]["state"] = running ? "running" : "stopped"
    try JSONEncoder().encode(record).write(to: path)
  }

  func fileBind(_ service: String, target: String) throws -> URL {
    let suffix = ":\(target):ro"
    let specification = try #require(try arguments(service).first { $0.hasSuffix(suffix) })
    return URL(fileURLWithPath: String(specification.dropLast(suffix.count)))
  }

  func volumes() throws -> [String] {
    let location = directory.appendingPathComponent("volumes")
    return try FileManager.default.contentsOfDirectory(atPath: location.path).map {
      String($0.dropLast(5))
    }
  }

  private static let stub = #"""
    #!/bin/sh
    set -eu
    emit() {
      printf '['
      separator=
      for record in "$1"/*.json; do
        [ -f "$record" ] || continue
        printf '%s' "$separator"
        cat "$record"
        separator=,
      done
      printf ']\n'
    }
    check_inventory() {
      [ -f volume-cleanup-ready ] || return 0
      mode=$(cat volume-cleanup-failure)
      case "$mode" in
        volume-*) [ "$1" = volume ] || return 0 ;;
        *) [ "$1" = container ] || return 0 ;;
      esac
      case "$mode" in
        *unavailable) ;;
        *) [ ! -f volume-cleanup-failed ] || return 0 ;;
      esac
      if [ "$mode" = volume-reattached ]; then mv volume-cleanup-consumer records/survivor.json; fi
      touch volume-cleanup-failed
      printf '%s inventory unavailable\n' "$1" >&2
      exit 97
    }
    case "$1" in
      list)
        if [ -f pending-removal ] && [ -f fail-removal-inventory ]; then
          rm fail-removal-inventory
          printf 'fixture inventory temporarily unavailable\n' >&2
          exit 97
        fi
        check_inventory container
        if [ -f pending-removal ] && [ -f staged-path ]; then
          [ -f "$(cat staged-path)" ] || exit 98
        fi
        emit records
        if [ -f pending-removal ]; then
          rm pending-removal
          if [ -f replace-after-removal ]; then
            if [ -f staged-path ]; then staged=$(cat staged-path); printf replacement > "$staged.next"; mv "$staged.next" "$staged"; fi
            printf '%s\n' '{"id":"cleanup","configuration":{"labels":{"com.docker.compose.project":"mountcheck","com.docker.compose.service":"data","com.docker.compose.oneoff":"True","com.docker.compose.config-hash":"fixture","com.docker.compose.run-id":"replacement","fixture.owner":"replacement"}},"status":{"state":"stopped"}}' > records/cleanup.json
          else
            rm records/cleanup.json
          fi
          if [ -f volume-cleanup-failure ]; then touch volume-cleanup-observe; fi
        elif [ -f volume-cleanup-observe ] && [ ! -f volume-cleanup-ready ]; then
          case $(cat volume-cleanup-failure) in
            in-use) mv volume-cleanup-consumer records/survivor.json ;;
            replacement)
              name=$(cat volume-cleanup-name)
              sed 's/"com.docker.compose.project":"mountcheck"/"com.docker.compose.project":"other"/' \
                "volumes/$name.json" > volume-cleanup-replacement
              mv volume-cleanup-replacement "volumes/$name.json"
              ;;
          esac
          touch volume-cleanup-ready
        fi
        ;;
      network) [ "$2" = list ]; printf '[]\n' ;;
      image)
        [ "$2" = inspect ]
        printf '[{"configuration":{"descriptor":{"digest":"sha256:test"}},"variants":[]}]\n'
        ;;
      volume)
        case "$2" in
          list) check_inventory volume; emit volumes ;;
          inspect)
            for name do :; done
            printf '['; cat "volumes/$name.json"; printf ']\n'
            ;;
          create)
            [ ! -f reject-volume-create ] || exit 43
            shift 2
            labels= sep=
            while [ "$#" -gt 1 ]; do
              case "$1" in
                --label)
                  value=
                  case "$2" in *=*) value=${2#*=} ;; esac
                  labels="$labels$sep\"${2%%=*}\":\"$value\""
                  sep=,
                  ;;
                -s|--opt) ;;
                *) exit 91 ;;
              esac
              shift 2
            done
            name=$1
            printf 'volume create %s\n' "$name" >> actions
            [ ! -f "volumes/$name.json" ] || exit 44
            printf '{"id":"%s","configuration":{"creationDate":1,"labels":{%s}}}' "$name" "$labels" > "volumes/$name.json"
            ;;
          delete)
            for name do :; done
            printf 'volume delete %s\n' "$name" >> actions
            for record in records/*.json; do
              [ -f "$record" ] || continue
              case "$(cat "$record")" in
                *'"volume":{"name":"'"$name"'"}'*) exit 45 ;;
              esac
            done
            rm "volumes/$name.json"
            rm -f "volume-data-$name"
            ;;
          *) exit 91 ;;
        esac
        ;;
      run)
        printf '%s\0' "$@" > args-run
        name= remove= run_id= mount= staged= cidfile= volume=
        shift
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --name) name=$2; shift ;;
            --cidfile) cidfile=$2; shift ;;
            --rm) remove=yes ;;
            --label)
              case "$2" in com.docker.compose.run-id=*) run_id=${2#*=} ;; esac
              shift
              ;;
            *:/settings:ro) staged=${1%:/settings:ro} ;;
            alpine:*) shift; break ;;
            type=volume,target=/scratch,source=*)
              volume=${1#*source=}
              mount=$(printf ',"mounts":[{"type":{"volume":{"name":"%s"}}}]' "$volume")
              ;;
          esac
          shift
        done
        if [ "${1:-}" = init-volume ]; then
          printf '%s' "$name" > "$cidfile"
          cp "volumes/$volume.json" init-volume
          if [ "$2" = replacement ]; then
            sed "s/$run_id/replacement/" init-volume > "volumes/$volume.json"
          fi
          exit 23
        fi
        if [ "$name" = cleanup ]; then
          [ "$remove" = yes ] || exit 90
          if [ -n "$staged" ]; then
            [ "$(cat "$staged")" = fixture-config ] || exit 97
            printf '%s\n' "$staged" > staged-path
          fi
          printf '{"id":"cleanup","configuration":{"labels":{"com.docker.compose.project":"mountcheck","com.docker.compose.service":"data","com.docker.compose.oneoff":"True","com.docker.compose.config-hash":"fixture","com.docker.compose.run-id":"%s","fixture.owner":"original"}%s},"status":{"state":"stopped"}}\n' "$run_id" "$mount" > records/cleanup.json
          if [ -f volume-cleanup-failure ]; then
            printf '%s\n' "$volume" > volume-cleanup-name
            printf '{"id":"survivor","configuration":{"labels":{}%s},"status":{"state":"stopped"}}\n' "$mount" > volume-cleanup-consumer
          fi
          touch pending-removal
          printf 'guest output\n'
          if [ "$1" = 143 ]; then kill -TERM "$$"; fi
          exit "$1"
        fi
        ;;
      create)
        name=$3
        service=${name#mountcheck-}; service=${service%-1}
        printf 'create %s\n' "$service" >> actions
        [ ! -f reject-create ] && [ ! -f "reject-create-$service" ] || exit 42
        printf '%s\0' "$@" > "args-$service"
        labels= mounts= sep= mount_sep=
        while [ "$#" -gt 1 ]; do
          case "$1" in
            --label)
              labels="$labels$sep\"${2%%=*}\":\"${2#*=}\""
              sep=,
              shift
              ;;
            --mount)
              spec=$2
              case "$spec" in
                type=volume,target=*,source=*)
                  target=${spec#type=volume,target=}; target=${target%%,source=*}
                  volume=${spec#*source=}; volume=${volume%,readonly}
                  mode=rw
                  [ "$volume" = "${spec#*source=}" ] || mode=ro
                  mount=$(printf '{"destination":"%s","type":{"volume":{"name":"%s"}},"options":["%s"]}' "$target" "$volume" "$mode")
                  mounts="$mounts$mount_sep$mount"
                  mount_sep=,
                  ;;
              esac
              shift
              ;;
            --volume)
              spec=$2
              path=${spec%%:*}
              target=${spec#*:}
              mode=rw
              case "$target" in *:ro) target=${target%:ro}; mode=ro ;; esac
              case "$path" in
                /*) mount=$(printf '{"destination":"%s","source":"%s","type":{"virtiofs":{}},"options":["%s"]}' "$target" "$path" "$mode") ;;
                *) mount=$(printf '{"destination":"%s","type":{"volume":{"name":"%s"}},"options":["%s"]}' "$target" "$path" "$mode") ;;
              esac
              mounts="$mounts$mount_sep$mount"
              mount_sep=,
              shift
              ;;
          esac
          shift
        done
        printf '{"id":"%s","configuration":{"labels":{%s},"mounts":[%s],"image":{"reference":"alpine:local","descriptor":{"digest":"sha256:test"}}},"status":{"state":"stopped"}}' "$name" "$labels" "$mounts" > "records/$name.json"
        ;;
      delete)
        for name do :; done
        service=${name#mountcheck-}; service=${service%-1}
        printf 'delete %s\n' "$service" >> actions
        rm "records/$name.json"
        for replacement in replacement-volumes/*.json; do
          [ -f "$replacement" ] || continue
          mv "$replacement" volumes/
        done
        ;;
      *) exit 90 ;;
    esac
    """#
}

extension Array {
  fileprivate var only: Element? { count == 1 ? first : nil }
}
