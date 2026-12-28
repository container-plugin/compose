import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct LongResourceNamesCLITests {
  @Test(arguments: [63, 64])
  func generatedReplicaNameAtAppleLimit(_ length: Int) throws {
    let project = String(repeating: "p", count: length - "-svc-1".count)
    let fixture = try NameFixture(
      project,
      """
      services:
        svc: {image: example.invalid/app:1, pull_policy: never, network_mode: none}
      """)
    defer { fixture.remove() }

    try fixture.succeeds(["create", "svc"])
    let row = try #require(try fixture.ps().only)
    let id = try #require(row["Name"].string)
    #expect(row["Project"].string == project)
    #expect(row["Service"] == "svc")
    #expect(row["State"] == "created")
    #expect((2...63).contains(id.utf8.count))
    if length == 63 { #expect(id == "\(project)-svc-1") }
    #expect(try fixture.record("containers", id)["configuration"]["labels"][Label.number] == "1")

    try fixture.succeeds(["down"])
    #expect(try fixture.ps().isEmpty)
    try fixture.seed(
      "containers", id,
      labels: [
        Label.project: "foreign", Label.service: "svc", Label.hash: "fixture",
      ])
    let conflict = try fixture.invoke(["create", "svc"])
    #expect(conflict.status != 0)
    #expect(conflict.error.contains(id))
    #expect(conflict.mutations.isEmpty)
    #expect(
      try fixture.record("containers", id)["configuration"]["labels"][Label.project] == "foreign")
  }

  @Test(arguments: [63, 64])
  func generatedOneOffNamesAtAppleLimit(_ length: Int) throws {
    let project = String(repeating: "p", count: length - "-svc-run-".count - 12)
    let fixture = try NameFixture(
      project,
      """
      services:
        svc: {image: example.invalid/app:1, pull_policy: never, network_mode: none}
      """)
    defer { fixture.remove() }

    let preview = try fixture.success(["--dry-run", "run", "-T", "-d", "--no-deps", "svc", "true"])
    let prefix = "[dry-run] container create "
    let create = try #require(preview.error.split(separator: "\n").first { $0.hasPrefix(prefix) })
    let planned = String(create.dropFirst(prefix.count))
    #expect((2...63).contains(planned.utf8.count))
    #expect(preview.error.split(separator: "\n").contains("[dry-run] container start \(planned)"))
    if length == 63 {
      #expect(planned.hasPrefix("\(project)-svc-run-"))
      #expect(planned.utf8.count == 63)
    }
    #expect(try fixture.records("containers").isEmpty)

    let run = ["run", "-T", "--no-deps"]
    try fixture.succeeds(run + ["svc", "true"])
    try fixture.succeeds(run + ["svc", "true"])
    let rows = try fixture.ps()
    try #require(rows.count == 2)
    let ids = rows.compactMap { $0["Name"].string }
    #expect(Set(ids).count == 2)
    #expect(ids.allSatisfy { (2...63).contains($0.utf8.count) })
    for row in rows {
      #expect(row["Project"].string == project)
      #expect(row["Service"] == "svc")
      #expect(row["State"] == "exited")
      #expect(row["ExitCode"] == 0)
    }
    let labels = try ids.map { try fixture.record("containers", $0)["configuration"]["labels"] }
    #expect(
      labels.allSatisfy { $0[Label.oneOff] == "True" && $0[Label.hash].string?.isEmpty == false })
    #expect(Set(labels.compactMap { $0[Label.runID].string }).count == 2)

    let explicit = String(repeating: "r", count: 63)
    try fixture.succeeds(run + ["--name", explicit, "svc", "true"])
    #expect(try fixture.ps().contains { $0["Name"].string == explicit })
    let invalid = explicit + "r"
    let rejected = try fixture.invoke(run + ["--name", invalid, "svc", "true"])
    #expect(rejected.status != 0)
    #expect(rejected.error.contains(invalid))
    #expect(rejected.mutations.isEmpty)
    try fixture.succeeds(["down", "--remove-orphans"])
    #expect(try fixture.ps().isEmpty)
  }

  @Test(arguments: [255, 256])
  func generatedVolumesConvergeAtAppleLimit(_ length: Int) throws {
    let project = "volume-limit"
    let stem = String(repeating: "v", count: length - project.utf8.count - 2)
    let first = stem + "a"
    let second = stem + "b"
    let external = String(repeating: "e", count: 255)
    let fixture = try NameFixture(
      project,
      """
      services:
        svc:
          image: example.invalid/app:1
          pull_policy: never
          network_mode: none
          volumes:
            - {type: volume, source: \(first), target: /first, volume: {nocopy: true}}
            - {type: volume, source: \(second), target: /second, volume: {nocopy: true}}
            - {type: volume, source: external, target: /external, volume: {nocopy: true}}
      volumes:
        \(first): {}
        \(second): {}
        external: {external: true, name: \(external)}
      """)
    defer { fixture.remove() }
    try fixture.seed(
      "volumes", external, labels: [Label.project: project, Label.volume: "external"])
    let before = try fixture.config()
    #expect(before["volumes"][first]["name"].string == "\(project)_\(first)")
    #expect(before["volumes"][second]["name"].string == "\(project)_\(second)")

    try fixture.succeeds(["create", "svc"])
    let volumes = try fixture.records("volumes")
    let managed = volumes.filter { $0["id"].string != external }
    try #require(managed.count == 2)
    #expect(managed.allSatisfy { $0["configuration"]["labels"][Label.project].string == project })
    let firstName = try #require(
      managed.first { $0["configuration"]["labels"][Label.volume].string == first }?["id"].string)
    let secondName = try #require(
      managed.first { $0["configuration"]["labels"][Label.volume].string == second }?["id"].string)
    #expect(firstName != secondName)
    #expect(firstName.utf8.count <= 255)
    #expect(secondName.utf8.count <= 255)
    if length == 255 {
      #expect(firstName == "\(project)_\(first)")
      #expect(secondName == "\(project)_\(second)")
    }
    let container = try #require(try fixture.records("containers").only)
    let mounted = container["configuration"]["mounts"].array
    #expect(
      mounted.first { $0["destination"] == "/first" }?["type"]["volume"]["name"].string == firstName
    )
    #expect(
      mounted.first { $0["destination"] == "/second" }?["type"]["volume"]["name"].string
        == secondName)
    #expect(
      mounted.first { $0["destination"] == "/external" }?["type"]["volume"]["name"].string
        == external)

    #expect(try fixture.success(["create", "svc"]).mutations.isEmpty)
    #expect(try fixture.records("volumes") == volumes)
    try fixture.succeeds(["down", "--volumes"])
    #expect(try fixture.records("volumes").compactMap { $0["id"].string } == [external])
    #expect(try fixture.config() == before)
  }

  @Test func overlongExplicitVolumeNameIsRejected() throws {
    let explicit = String(repeating: "v", count: 256)
    let fixture = try NameFixture(
      "explicit-volume-limit",
      """
      services:
        svc:
          image: example.invalid/app:1
          pull_policy: never
          network_mode: none
          volumes: [data:/data]
      volumes:
        data: {name: \(explicit)}
      """)
    defer { fixture.remove() }

    let rejected = try fixture.invoke(["create", "svc"])
    #expect(rejected.status != 0)
    #expect(rejected.error.contains(explicit))
    #expect(rejected.mutations.isEmpty)
  }

  @available(macOS 26, *)
  @Test func longGeneratedNetworksConvergeAndKeepAliasesAndOwnership() throws {
    let project = String(repeating: "p", count: 56)
    let fixture = try NameFixture(
      project,
      """
      services:
        consumer:
          image: example.invalid/app:1
          pull_policy: never
        publisher:
          image: example.invalid/app:1
          pull_policy: never
          networks:
            default: {aliases: [public-alias]}
            default-extra: {aliases: [private-alias]}
      networks:
        default-extra: {}
      """)
    defer { fixture.remove() }
    let source = try Data(contentsOf: fixture.source)
    let before = try fixture.config()
    #expect(before["name"].string == project)
    #expect(before["networks"]["default"]["name"].string == "\(project)_default")
    #expect(before["networks"]["default-extra"]["name"].string == "\(project)_default-extra")
    #expect(before["services"]["publisher"]["networks"]["default"]["aliases"] == ["public-alias"])

    let up = ["up", "-d", "--no-build"]
    try fixture.succeeds(up + ["--no-start"])
    let networks = try fixture.records("networks")
    try #require(networks.count == 2)
    let names = networks.compactMap { $0["id"].string }
    #expect(Set(names).count == 2)
    #expect(names.allSatisfy { (1...63).contains($0.utf8.count) })
    let named: (String) throws -> String = { key in
      let network = try #require(
        networks.first { $0["configuration"]["labels"][Label.network].string == key })
      let labels = network["configuration"]["labels"]
      #expect(labels[Label.project].string == project)
      #expect(labels[Label.hash].string?.isEmpty == false)
      return try #require(network["id"].string)
    }
    let defaultID = try named("default")
    let extraID = try named("default-extra")

    let created = try fixture.ps()
    #expect(created.allSatisfy { $0["State"] == "created" })
    try fixture.setRunning()
    try fixture.succeeds(["run", "-T", "--rm", "--no-deps", "consumer", "true"])
    let initial = try fixture.ps()
    try #require(initial.count == 2)
    let consumer = try #require(initial.first { $0["Service"] == "consumer" })
    let consumerID = try #require(consumer["Name"].string)
    let publisher = try #require(initial.first { $0["Service"] == "publisher" })
    let publisherID = try #require(publisher["Name"].string)
    #expect(Set([consumerID, publisherID]).count == 2)
    #expect([consumerID, publisherID].allSatisfy { (2...63).contains($0.utf8.count) })
    #expect(initial.allSatisfy { $0["State"] == "running" && $0["Project"].string == project })
    #expect(consumer["Networks"].string == defaultID)
    #expect(
      Set(publisher["Networks"].string?.split(separator: ",").map(String.init) ?? []) == Set(names))

    let publicAddress = try fixture.address(of: publisherID, in: defaultID)
    let privateAddress = try fixture.address(of: publisherID, in: extraID)
    #expect(try fixture.addresses(for: publisherID, in: consumerID) == [publicAddress])
    #expect(try fixture.addresses(for: "publisher", in: consumerID) == [publicAddress])
    #expect(try fixture.addresses(for: "public-alias", in: consumerID) == [publicAddress])
    #expect(try fixture.addresses(for: "private-alias", in: consumerID).isEmpty)
    #expect(try fixture.addresses(for: "private-alias", in: publisherID) == [privateAddress])

    let repeatUp = try fixture.success(up)
    #expect(repeatUp.mutations.isEmpty)
    #expect(try fixture.records("networks") == networks)
    #expect(
      try fixture.ps().compactMap { $0["Name"].string } == initial.compactMap { $0["Name"].string })

    let scaleUp = up + ["--no-start", "--scale", "publisher=3"]
    try fixture.succeeds(scaleUp)
    let scaled = try fixture.ps()
    try #require(scaled.count == 4)
    let replicas = scaled.filter { $0["Service"] == "publisher" }.compactMap { $0["Name"].string }
    #expect(Set(replicas).count == 3)
    #expect(replicas.contains(publisherID))
    #expect(replicas.allSatisfy { (2...63).contains($0.utf8.count) })
    #expect(scaled.allSatisfy { $0["Project"].string == project })
    #expect(scaled.count(where: { $0["State"] == "running" }) == 2)
    #expect(scaled.count(where: { $0["State"] == "created" }) == 2)
    let numbers = try replicas.map {
      try fixture.record("containers", $0)["configuration"]["labels"][Label.number].string
    }
    #expect(Set(numbers.compactMap { $0 }) == ["1", "2", "3"])
    #expect(try fixture.records("networks") == networks)
    try fixture.succeeds(["scale", "publisher=1"])
    #expect(
      try fixture.ps().compactMap { $0["Name"].string } == initial.compactMap { $0["Name"].string })
    try fixture.succeeds(scaleUp)
    #expect(
      Set(try fixture.ps().compactMap { $0["Name"].string })
        == Set(scaled.compactMap { $0["Name"].string }))

    try fixture.seed(
      "networks", "foreign-net", labels: [Label.project: "foreign", Label.network: "default"])
    try fixture.seed(
      "containers", "foreign-container",
      labels: [
        Label.project: "foreign", Label.service: "publisher", Label.hash: "foreign",
      ])
    try fixture.succeeds(["down"])
    #expect(try fixture.ps().isEmpty)
    #expect(try fixture.records("networks").compactMap { $0["id"].string } == ["foreign-net"])
    #expect(
      try fixture.records("containers").compactMap { $0["id"].string } == ["foreign-container"])
    #expect(try fixture.config() == before)
    #expect(try Data(contentsOf: fixture.source) == source)

    try fixture.seed(
      "networks", defaultID, labels: [Label.project: "foreign", Label.network: "default"])
    let conflict = try fixture.invoke(up)
    #expect(conflict.status != 0)
    #expect(conflict.error.contains(defaultID))
    #expect(conflict.mutations.isEmpty)
    #expect(
      try fixture.record("networks", defaultID)["configuration"]["labels"][Label.project]
        == "foreign")
  }

  @available(macOS 26, *)
  @Test(arguments: [
    ["Front", "FRONT", "front"],
    ["tail-", "tail.", "tail_", "tail"],
    ["_-.", String(repeating: "A", count: 58) + "-", String(repeating: "a", count: 64)],
  ])
  func generatedNetworksWithAppleIncompatibleCharactersKeepTheirIdentity(_ keys: [String]) throws {
    let project = "network-edge"
    let external = "literal-external"
    let keysAndExternal = keys + ["External."]
    let serviceNetworks = keysAndExternal.map { "\"\($0)\"" }.joined(separator: ", ")
    let managedNetworks = keys.map { "  \"\($0)\": {}" }.joined(separator: "\n")
    let fixture = try NameFixture(
      project,
      """
      services:
        svc:
          image: example.invalid/app:1
          pull_policy: never
          networks: [\(serviceNetworks)]
      networks:
      \(managedNetworks)
        "External.": {external: true, name: \(external)}
      """)
    defer { fixture.remove() }
    try fixture.seed(
      "networks", external, labels: [Label.project: project, Label.network: "External."])

    let before = try fixture.config()
    #expect(Set(before["services"]["svc"]["networks"].object.keys) == Set(keysAndExternal))
    for key in keys {
      #expect(before["networks"][key]["name"].string == "\(project)_\(key)")
    }
    #expect(before["networks"]["External."]["name"].string == external)

    try fixture.succeeds(["create", "svc"])
    let networks = try fixture.records("networks")
    let names = Set(networks.compactMap { $0["id"].string })
    #expect(names.count == keysAndExternal.count)
    for key in keys {
      let record = try #require(
        networks.first { $0["configuration"]["labels"][Label.network].string == key })
      let id = try #require(record["id"].string)
      #expect(record["configuration"]["labels"][Label.project].string == project)
      #expect(id.wholeMatch(of: #/[a-z0-9](?:[a-z0-9._-]{0,61}[a-z0-9])?/#) != nil)
      if ["front", "tail"].contains(key) { #expect(id == "\(project)_\(key)") }
    }
    let container = try #require(try fixture.records("containers").only)
    let attachments = container["configuration"]["networks"].array
    #expect(Set(attachments.compactMap { $0["network"].string }) == names)
    #expect(attachments.count == keysAndExternal.count)

    #expect(try fixture.success(["create", "svc"]).mutations.isEmpty)
    #expect(try fixture.records("networks") == networks)
    try fixture.succeeds(["down"])
    #expect(try fixture.records("containers").isEmpty)
    #expect(try fixture.records("networks").compactMap { $0["id"].string } == [external])
    #expect(try fixture.config() == before)
  }

  @available(macOS 26, *)
  @Test(arguments: ["name: Literal", "external: true, name: literal-", "external: true"])
  func rejectsAppleIncompatibleLiteralNetworkNames(_ declaration: String) throws {
    let fixture = try NameFixture(
      "network-literal",
      """
      services:
        svc:
          image: example.invalid/app:1
          pull_policy: never
          networks: [Net.]
      networks:
        Net.: {\(declaration)}
      """)
    defer { fixture.remove() }
    let expected = try #require(try fixture.config()["networks"]["Net."]["name"].string)
    let rejected = try fixture.invoke(["create", "svc"])
    #expect(rejected.status != 0)
    #expect(rejected.error.contains("invalid Apple network name '\(expected)'"))
    #expect(rejected.mutations.isEmpty)
  }

  @available(macOS 26, *)
  @Test func explicitAndExternalNamesRemainLiteral() throws {
    let project = String(repeating: "p", count: 55)
    let explicit = String(repeating: "c", count: 63)
    let external = String(repeating: "e", count: 63)
    let fixture = try NameFixture(
      project,
      """
      services:
        svc:
          image: example.invalid/app:1
          pull_policy: never
          container_name: \(explicit)
          networks: [default, managed, external]
      networks:
        managed: {name: literal-managed}
        external: {external: true, name: \(external)}
      """)
    defer { fixture.remove() }
    try fixture.seed("networks", external, labels: [:])
    try fixture.succeeds(["create"])
    let row = try #require(try fixture.ps().only)
    #expect(row["Name"].string == explicit)
    #expect(row["State"] == "created")
    let names = Set(["\(project)_default", "literal-managed", external])
    #expect(Set(row["Networks"].string?.split(separator: ",").map(String.init) ?? []) == names)
    #expect(Set(try fixture.records("networks").compactMap { $0["id"].string }) == names)
    try fixture.succeeds(["down"])
    #expect(try fixture.records("networks").compactMap { $0["id"].string } == [external])

    let invalidNetwork = "\(project)_explicit"
    let invalidContainer = explicit + "c"
    for (container, declaration, invalid) in [
      (invalidContainer, "", invalidContainer),
      (explicit, "name: \(invalidNetwork)", invalidNetwork),
      (explicit, "external: true, name: \(invalidNetwork)", invalidNetwork),
    ] {
      try fixture.write(
        """
        services:
          svc:
            image: example.invalid/app:1
            pull_policy: never
            container_name: \(container)
            networks: [explicit]
        networks:
          explicit: {\(declaration)}
        """)
      let result = try fixture.invoke(["create"])
      #expect(result.status != 0)
      #expect(result.error.contains(invalid), Comment(rawValue: result.error))
      #expect(result.mutations.isEmpty)
    }
  }
}

private struct NameFixture {
  struct Result {
    let status: Int32
    let output: String
    let error: String
    let mutations: String
  }

  let directory: URL
  let project: String
  let executable: URL
  var source: URL { directory.appendingPathComponent("compose.yaml") }

  init(_ project: String, _ model: String) throws {
    executable = try composeExecutable()
    self.project = project
    let files = FileManager.default
    directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    do {
      for entry in ["containers", "networks", "volumes"] {
        try files.createDirectory(
          at: directory.appendingPathComponent(entry), withIntermediateDirectories: false)
      }
      try write(model)
      let stub = directory.appendingPathComponent("container")
      try Data(Self.stub.utf8).write(to: stub)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
    } catch {
      remove()
      throw error
    }
  }

  func write(_ model: String) throws {
    try Data("name: \(project)\n\(model)\n".utf8).write(to: source)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func seed(_ kind: String, _ id: String, labels: [String: String]) throws {
    let record: Value = [
      "id": .string(id), "configuration": ["labels": .object(labels.mapValues(Value.string))],
      "status": ["state": "stopped"],
    ]
    let path = recordPath(kind, id)
    if kind == "volumes" {
      try FileManager.default.createDirectory(
        at: path.deletingLastPathComponent(), withIntermediateDirectories: false)
    }
    try Data(record.json().utf8).write(to: path)
  }

  func record(_ kind: String, _ id: String) throws -> Value {
    try Value.parseJSON(String(contentsOf: recordPath(kind, id), encoding: .utf8))
  }

  private func recordPath(_ kind: String, _ id: String) -> URL {
    directory.appendingPathComponent(
      kind == "volumes" ? "volumes/\(id)/record.json" : "\(kind)/\(id).json")
  }

  func records(_ kind: String) throws -> [Value] {
    try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(kind).path)
      .sorted().map {
        try record(kind, kind == "volumes" ? $0 : String($0.dropLast(".json".count)))
      }
  }

  func setRunning() throws {
    for var record in try records("containers") {
      let id = try #require(record["id"].string)
      record["status"] = [
        "state": "running", "startedDate": "2026-01-01T01:00:00Z",
        "networks": record["configuration"]["networks"],
      ]
      let path = directory.appendingPathComponent("containers/\(id).json")
      try Data(record.json().utf8).write(to: path)
    }
  }

  func address(of id: String, in network: String) throws -> String {
    let networks = try record("containers", id)["status"]["networks"].array
    let endpoint = try #require(networks.first { $0["network"].string == network })
    return try #require(
      endpoint["ipv4Address"].string?.split(separator: "/").first.map(String.init))
  }

  func addresses(for name: String, in id: String) throws -> Set<String> {
    let mounts = try record("containers", id)["configuration"]["mounts"].array
    let path = try #require(mounts.first { $0["destination"] == "/etc/hosts" }?["source"].string)
    let hosts = try String(contentsOfFile: path, encoding: .utf8)
    return Set(
      hosts.split(separator: "\n").compactMap { line in
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.dropFirst().contains(Substring(name)) else { return nil }
        return fields.first.map(String.init)
      })
  }

  func ps() throws -> [Value] {
    let result = try success(["ps", "-a", "--format", "json"])
    return try result.output.split(separator: "\n").map { try Value.parseJSON(String($0)) }
  }

  func config() throws -> Value {
    try Value.parseJSON(success(["config", "--format", "json"]).output)
  }

  func succeeds(_ arguments: [String]) throws {
    _ = try success(arguments)
  }

  func success(_ arguments: [String]) throws -> Result {
    let result = try invoke(arguments)
    try #require(result.status == 0, Comment(rawValue: result.error))
    return result
  }

  func invoke(_ arguments: [String]) throws -> Result {
    let stdout = directory.appendingPathComponent("stdout")
    let stderr = directory.appendingPathComponent("stderr")
    let mutations = directory.appendingPathComponent("mutations")
    for path in [stdout, stderr, mutations] { try Data().write(to: path) }
    let output = try FileHandle(forWritingTo: stdout)
    let error = try FileHandle(forWritingTo: stderr)
    let finished = DispatchSemaphore(value: 0)
    defer {
      try? output.close()
      try? error.close()
    }
    let child = Process()
    child.executableURL = executable
    child.currentDirectoryURL = directory
    child.arguments = ["--parallel", "1", "--progress", "plain"] + arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path, "TMPDIR": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin",
    ]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = error
    child.terminationHandler = { _ in finished.signal() }
    try child.run()
    defer {
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
    }
    try #require(finished.wait(timeout: .now() + .seconds(15)) == .success, "\(arguments)")
    return try Result(
      status: child.terminationStatus, output: String(contentsOf: stdout, encoding: .utf8),
      error: String(contentsOf: stderr, encoding: .utf8),
      mutations: String(contentsOf: mutations, encoding: .utf8))
  }

  private static let stub = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use JSON::PP qw(decode_json encode_json);
    my $image = {reference => "example.invalid/app:1", descriptor => {digest => "sha256:" . ("1" x 64)}};
    my $time = "2026-01-01T00:00:00Z";

    sub read_record {
      my ($path) = @_;
      open my $file, "<", $path or die "$path: $!";
      local $/;
      return decode_json(<$file>);
    }
    sub put_record {
      my ($path, $record) = @_;
      open my $file, ">", "$path.new" or die "$path: $!";
      print {$file} encode_json($record);
      close $file or die "$path: $!";
      rename "$path.new", $path or die "$path: $!";
    }
    sub records {
      my ($kind) = @_;
      return map { read_record($_) } glob "volumes/*/record.json" if $kind eq "volumes";
      return map { read_record($_) } glob "$kind/*.json";
    }
    sub mutated {
      open my $log, ">>", "mutations" or die $!;
      print {$log} "@_\n";
      close $log or die $!;
    }
    sub labels_and_flags {
      my %flags;
      while (@_) {
        my $flag = shift;
        if ($flag =~ /\A--(?:name|label|network|volume|mount)\z/) {
          push @{$flags{$flag}}, shift;
        }
      }
      my %labels = map { split(/=/, $_, 2) } @{$flags{"--label"} // []};
      return (\%labels, \%flags);
    }

    my $cmd = shift;
    if ($cmd eq "list") {
      print encode_json([records("containers")]);
    } elsif ($cmd eq "image" && $ARGV[0] eq "inspect") {
      print encode_json([{configuration => {name => $image->{reference}, descriptor => $image->{descriptor}}, variants => []}]);
    } elsif ($cmd eq "volume") {
      my $op = shift;
      if ($op eq "list") {
        print encode_json([records("volumes")]);
      } elsif ($op eq "create") {
        my $id = pop;
        die "invalid volume $id" unless $id =~ /\A[A-Za-z0-9][A-Za-z0-9._-]{0,254}\z/;
        mkdir "volumes/$id" or die "create volume $id: $!";
        my ($labels) = labels_and_flags(@ARGV);
        put_record("volumes/$id/record.json", {id => $id, configuration => {name => $id, labels => $labels}});
        mutated("volume", "create", $id);
      } elsif ($op eq "delete") {
        my $id = pop;
        for my $record (records("containers")) {
          die "volume $id is still attached" if grep { ($_->{type}{volume}{name} // "") eq $id } @{$record->{configuration}{mounts} // []};
        }
        unlink "volumes/$id/record.json" or die "delete volume record $id: $!";
        rmdir "volumes/$id" or die "delete volume $id: $!";
        mutated("volume", "delete", $id);
      } else {
        die "unexpected volume operation $op";
      }
    } elsif ($cmd eq "network") {
      my $op = shift;
      if ($op eq "list") {
        print encode_json([records("networks")]);
      } elsif ($op eq "create") {
        my $id = pop;
        die "invalid network $id" unless $id =~ /\A[a-z0-9](?:[a-z0-9._-]{0,61}[a-z0-9])?\z/;
        my $path = "networks/$id.json";
        die "duplicate network $id" if -e $path;
        my ($labels) = labels_and_flags(@ARGV);
        my @networks = records("networks");
        my $next = 21;
        for my $record (@networks) {
          my $subnet = $record->{status}{subnet} // 0;
          $next = $subnet + 1 if $subnet >= $next;
        }
        put_record($path, {id => $id, configuration => {labels => $labels, creationDate => $time}, status => {subnet => $next}});
        mutated("network", "create", $id);
      } elsif ($op eq "delete") {
        my $id = pop;
        for my $record (records("containers")) {
          die "network $id is still attached" if grep { $_->{network} eq $id } @{$record->{configuration}{networks} // []};
        }
        unlink "networks/$id.json" or die "delete network $id: $!";
        mutated("network", "delete", $id);
      } else {
        die "unexpected network operation $op";
      }
    } elsif ($cmd eq "create" || $cmd eq "run") {
      if ($cmd eq "run" && grep { $_ eq "--rm" } @ARGV) {
        exit 0;
      }
      my ($labels, $flags) = labels_and_flags(@ARGV);
      my ($id) = @{$flags->{"--name"}};
      die "invalid container $id" unless $id =~ /\A[A-Za-z0-9][A-Za-z0-9._-]{1,62}\z/;
      my $path = "containers/$id.json";
      die "duplicate container $id" if -e $path;
      my @networks;
      my $number = 2;
      for my $record (records("containers")) {
        for my $endpoint (@{$record->{configuration}{networks} // []}) {
          my ($last) = $endpoint->{ipv4Address} =~ /\.(\d+)\/24\z/;
          $number = $last + 1 if $last >= $number;
        }
      }
      for my $spec (@{$flags->{"--network"} // []}) {
        my ($network) = split /,/, $spec;
        next if $network eq "none";
        my $subnet = read_record("networks/$network.json")->{status}{subnet} // 20;
        push @networks, {network => $network, ipv4Address => "192.0.$subnet.$number/24"};
      }
      my @mounts;
      for my $spec (@{$flags->{"--volume"} // []}) {
        my ($source, $target) = split /:/, $spec;
        push @mounts, {source => $source, destination => $target};
      }
      for my $spec (@{$flags->{"--mount"} // []}) {
        my %fields = map { split(/=/, $_, 2) } grep { index($_, "=") >= 0 } split /,/, $spec;
        next unless $fields{type} eq "volume";
        my $name = $fields{source};
        die "missing volume $name" unless -f "volumes/$name/record.json";
        push @mounts, {destination => $fields{target}, type => {volume => {name => $name}}};
      }
      my $status = {state => "stopped"};
      if ($cmd eq "run") {
        $status->{startedDate} = $time;
        $status->{exitCode} = 0;
      }
      put_record($path, {
        id => $id,
        configuration => {labels => $labels, image => $image, creationDate => $time, networks => \@networks, mounts => \@mounts},
        status => $status,
      });
      mutated($cmd, $id);
    } elsif ($cmd eq "stop") {
      my $id = pop;
      my $path = "containers/$id.json";
      my $record = read_record($path);
      $record->{status}{state} = "stopped";
      put_record($path, $record);
      mutated($cmd, $id);
    } elsif ($cmd eq "delete") {
      my $id = pop;
      unlink "containers/$id.json" or die "delete container $id: $!";
      mutated($cmd, $id);
    } else {
      die "unexpected Apple CLI call: $cmd @ARGV";
    }
    """#
}

extension Array {
  fileprivate var only: Element? { count == 1 ? first : nil }
}
