import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct CommitTests {
  @Test func defaultCommitPausesOnlyTheSelectedReplica() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.record(2)
    try fixture.write("check-lock")
    let result = try fixture.invoke(["commit", "--index", "2", "web", "test/image:snapshot"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(result.output.isEmpty)
    #expect(try fixture.loadedImageName() == "docker.io/test/image:snapshot")
    #expect(try fixture.read("snapshot") == "snapshot-web-2 paused\n")
    #expect(try fixture.read("signals") == "STOP snapshot-web-2\nCONT snapshot-web-2\n")
    #expect(
      try fixture.read("lock-error").contains("another Compose operation is modifying project"))
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
  }

  @Test func commitsWithoutChangingTheExistingGuestState() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.record(2, state: "stopped")
    let live = try fixture.invoke(["commit", "--pause=false", "web", "test/image:live"])
    try #require(live.status == 0, Comment(rawValue: live.error))
    #expect(try fixture.read("snapshot") == "snapshot-web-1 running\n")
    let stopped = try fixture.invoke(["commit", "--index=2", "web", "test/image:stopped"])
    try #require(stopped.status == 0, Comment(rawValue: stopped.error))
    #expect(try fixture.read("snapshot") == "snapshot-web-2 stopped\n")
    try #require(try fixture.invoke(["pause", "web"]).status == 0)
    let paused = try fixture.invoke(["commit", "--pause", "web", "test/image:paused"])
    try #require(paused.status == 0, Comment(rawValue: paused.error))
    #expect(try fixture.read("snapshot") == "snapshot-web-1 paused\n")
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\n")
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output == "snapshot-web-1\n")
  }

  @Test func omittedRepositoryUsesAUniqueLocalTag() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let first = try fixture.invoke(["commit", "-p=false", "web"])
    let second = try fixture.invoke(["commit", "-p=false", "web"])
    try #require(first.status == 0 && second.status == 0)
    let prefix = "docker.io/container-compose/commit:"
    #expect(first.output != second.output)
    for result in [first, second] {
      #expect(result.output.hasPrefix(prefix))
      let tag = result.output.dropFirst(prefix.count).trimmingCharacters(in: .newlines)
      #expect(UUID(uuidString: tag) != nil)
    }
  }

  @Test func dryRunPreviewsTheCommitWithoutChangingGuestState() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["--dry-run", "commit", "web", "test/image:preview"])
    #expect(result.status == 0 && result.output.isEmpty)
    #expect(result.error == "snapshot-web-1 Committing\nsnapshot-web-1 Committed\n")
    #expect(!fixture.exists("snapshot") && !fixture.exists("signals"))
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
  }

  @Test(arguments: ["quiet", "json", "plain"])
  func commitProgressDescribesTheSavedImageWithoutNativeOutput(_ mode: String) throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let flags = ["--progress", mode]
    let command = ["commit", "web", "test/image:result"]
    for preview in [true, false] {
      let result = try fixture.invoke(flags + (preview ? ["--dry-run"] : []) + command)
      try #require(result.status == 0, Comment(rawValue: result.error))
      #expect(result.output.isEmpty)
      #expect(fixture.exists("loaded") == !preview)
      let done: String
      if preview {
        done = "Committed"
      } else {
        let index = try Value.parseJSON(fixture.read("loaded/index.json"))
        let manifest = try #require(index["manifests"].array.first?["digest"].string)
        done = "Committed as " + manifest
      }
      switch mode {
      case "quiet": #expect(result.error.isEmpty)
      case "json":
        let events = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
        #expect(
          events == [
            ["id": "snapshot-web-1", "status": "Working", "text": "Committing"],
            ["id": "snapshot-web-1", "status": "Done", "text": .string(done)],
          ])
      default: #expect(result.error == "snapshot-web-1 Committing\nsnapshot-web-1 \(done)\n")
      }
    }
  }

  @Test func commitReportsExportErrorsAsJSON() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.write("export-failure")
    let result = try fixture.invoke(["--progress=json", "commit", "web", "test/image:failure"])
    #expect(result.status == 36 && result.output.isEmpty)
    let lines = try result.error.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(lines.last?["error"] == true)
    #expect(lines.last?["message"] == "export unavailable")
    #expect(!fixture.exists("loaded"))
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\nCONT snapshot-web-1\n")
  }

  @Test func commitFailureResumesTheGuestAndPreservesTheNativeExitCode() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.write("commit-failure")
    let result = try fixture.invoke(["commit", "web", "test/image:failure"])
    #expect(result.status == 37)
    #expect(try fixture.read("snapshot") == "snapshot-web-1 paused\n")
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\nCONT snapshot-web-1\n")
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
  }

  @Test(arguments: [SIGINT, SIGTERM])
  func interruptRestoresTheGuest(signal: Int32) throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.write("interrupt", "\(signal)\n")
    let result = try fixture.invoke(["commit", "web", "test/image:interrupt"])
    #expect(result.status == 128 + signal, Comment(rawValue: result.error))
    #expect(result.output.isEmpty)
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\nCONT snapshot-web-1\n")
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
  }

  @Test func resumeFailureLeavesTheGuestAvailableForUnpause() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.write("resume-failure")
    let result = try fixture.invoke(["commit", "web", "test/image:resume"])
    #expect(result.status == 38)
    #expect(try fixture.loadedImageName() == "docker.io/test/image:resume")
    #expect(result.error.contains("unpause web"))
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output == "snapshot-web-1\n")
    try FileManager.default.removeItem(
      at: fixture.directory.appendingPathComponent("resume-failure"))
    try #require(try fixture.invoke(["unpause", "web"]).status == 0)
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output.isEmpty)
  }

  @Test func rejectsAReplacementBeforeTakingItsSnapshotOrResumingIt() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.record(1, creationDate: "2026-01-02T00:00:00Z", destination: "replacement")
    let result = try fixture.invoke(["commit", "web", "test/image:replaced"])
    #expect(result.status != 0 && result.error.contains("changed"))
    #expect(!fixture.exists("snapshot"))
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\n")
  }

  @Test func appliesCommitMetadataWithoutChangingTheService() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "commit", "--author=Compose Tests", "-m", "first snapshot",
      "-c", "ENV KEEP=updated NEW=\"with spaces\"", "-c", "LABEL test.status=ready",
      "-c", "WORKDIR state", "-c", "USER 123:456", "-c", "STOPSIGNAL SIGQUIT",
      "-c", #"ENTRYPOINT ["sh","-ec"]"#, "-c", #"CMD ["echo ready"]"#,
      "-c", "EXPOSE 8000/tcp 5000/udp", "-c", #"VOLUME ["/var/data"]"#,
      "web", "test/image:metadata",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    #expect(try fixture.loadedImageName() == "docker.io/test/image:metadata")
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\nCONT snapshot-web-1\n")
    let config = try fixture.loadedConfiguration()
    #expect(config["author"] == "Compose Tests")
    #expect(config["history"].array.last?["comment"] == "first snapshot")
    let process = config["config"]
    #expect(process["Env"] == ["KEEP=updated", "ORIGINAL=1", "NEW=with spaces"])
    #expect(process["WorkingDir"] == "/app/state")
    #expect(process["User"] == "123:456")
    #expect(process["Labels"]["test.status"] == "ready")
    #expect(process["Labels"]["inherited"] == "yes")
    #expect(process["StopSignal"] == "SIGQUIT")
    #expect(process["Entrypoint"] == ["sh", "-ec"])
    #expect(process["Cmd"] == ["echo ready"])
    #expect(process["ExposedPorts"] == ["8000/tcp": [:], "5000/udp": [:]])
    #expect(process["Volumes"] == ["/var/data": [:]])
  }

  @Test func commitExpandsOnlyImageVariablesInInstructionOrder() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "commit", "-c", #"ENV KEEP="new value" SAME=$KEEP EMPTY="#,
      "-c", #"ENV NEXT="$KEEP" QUOTED='$KEEP' ESCAPED=\$KEEP HOST=$HOME"#,
      "-c", #"LABEL previous=$SAME defaulted=${EMPTY:-fallback} set=${KEEP:+yes}"#,
      "-c", #"WORKDIR "sub dir/$SAME""#, "-c", "USER $ORIGINAL:7",
      "-c", #"VOLUME ["/srv/$SAME", "cache"]"#, "-c", "CMD echo $KEEP",
      "web", "test/image:metadata",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let config = try fixture.loadedConfiguration()["config"]
    #expect(
      config["Env"] == [
        "KEEP=new value", "ORIGINAL=1", "SAME=initial", "EMPTY=", "NEXT=new value",
        "QUOTED=$KEEP", "ESCAPED=$KEEP", "HOST=",
      ])
    #expect(config["Labels"]["previous"] == "initial")
    #expect(config["Labels"]["defaulted"] == "fallback")
    #expect(config["Labels"]["set"] == "yes")
    #expect(config["WorkingDir"] == "/app/sub dir/initial")
    #expect(config["User"] == "1:7")
    #expect(config["Volumes"] == ["/srv/initial": [:], "cache": [:]])
    #expect(config["Cmd"] == ["/bin/sh", "-c", "echo $KEEP"])
  }

  @Test func commitPreservesBuildTriggersHealthChecksAndPortRanges() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "commit", "-c", "ONBUILD RUN echo $KEEP", "-c", "ONBUILD LABEL stage=ready",
      "-c", "ENV PORTS=9000-9002", "-c", "EXPOSE $PORTS/UDP 9001/udp 0",
      "-c", "STOPSIGNAL SIGRTMIN+2",
      "-c",
      "HEALTHCHECK --interval=1m --timeout=3s --start-period=1.5s --start-interval=20ms --retries=4 CMD test -n \"$KEEP\"",
      "web", "test/image:metadata",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let config = try fixture.loadedConfiguration()["config"]
    #expect(config["OnBuild"] == ["RUN echo $KEEP", "LABEL stage=ready"])
    #expect(
      config["ExposedPorts"] == ["9000/udp": [:], "9001/udp": [:], "9002/udp": [:], "0/tcp": [:]])
    #expect(config["StopSignal"] == "SIGRTMIN+2")
    #expect(
      config["Healthcheck"] == [
        "Test": ["CMD-SHELL", "test -n \"$KEEP\""], "Interval": 60_000_000_000,
        "Timeout": 3_000_000_000, "StartPeriod": 1_500_000_000,
        "StartInterval": 20_000_000, "Retries": 4,
      ])
  }

  @Test(arguments: ["NONE", #"CMD ["echo","$KEEP"]"#])
  func lastCommitHealthCheckReplacesPriorSettings(_ value: String) throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke([
      "commit", "-c", "HEALTHCHECK --retries=4 CMD false", "-c", "HEALTHCHECK \(value)",
      "web", "test/image:metadata",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let check = try fixture.loadedConfiguration()["config"]["Healthcheck"]
    let expected: Value = value == "NONE" ? ["NONE"] : ["CMD", "echo", "$KEEP"]
    #expect(check == ["Test": expected])
  }

  @Test func commitRetainsMetadataOmittedByAppleImageInspect() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let base: Value = [
      "Volumes": ["/data": [:]], "ExposedPorts": ["8080/tcp": [:]],
      "OnBuild": ["RUN echo first"], "Shell": ["/bin/ash", "-ec"],
      "Healthcheck": ["Test": ["CMD", "true"], "Interval": 1_000_000_000],
    ]
    try fixture.sourceImage(base)
    let result = try fixture.invoke([
      "commit", "-c", "ONBUILD RUN echo second", "-c", "CMD echo sample",
      "web", "test/image:metadata",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let config = try fixture.loadedConfiguration()["config"]
    for key in ["Volumes", "ExposedPorts", "Shell", "Healthcheck"] {
      #expect(config[key] == base[key])
    }
    #expect(config["OnBuild"] == ["RUN echo first", "RUN echo second"])
    #expect(config["Cmd"] == ["/bin/ash", "-ec", "echo sample"])
  }

  @Test func defaultCommitKeepsTheReplicaPortsSignalAndExplicitHostname() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.sourceImage(["ExposedPorts": ["3210/tcp": [:]], "StopSignal": "SIGUSR1"])
    let file = "records/snapshot-web-1.json"
    var record = try Value.parseJSON(fixture.read(file))
    record["configuration"]["labels"][Label.exposedPorts] = "8001-8002/udp,3210"
    record["configuration"]["labels"][Label.stopSignal] = "SIGQUIT"
    record["configuration"]["publishedPorts"] = [
      ["hostPort": 50432, "containerPort": 8901, "count": 2, "proto": "tcp"]
    ]
    record["configuration"]["initProcess"]["environment"] = ["HOSTNAME=kept"]
    try fixture.write(file, record.json())
    try fixture.write(
      "compose.yaml",
      "services: {web: {image: 'alpine:3', expose: ['9999'], stop_signal: SIGKILL, entrypoint: [tail]}}"
    )
    let result = try fixture.invoke(["commit", "web", "test/image:service"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let config = try fixture.loadedConfiguration()["config"]
    #expect(config["Env"] == ["HOSTNAME=kept"])
    #expect(config["StopSignal"] == "SIGQUIT")
    #expect(config["Entrypoint"].isNull)
    #expect(config["Cmd"] == ["tail", "-f", "/dev/null"])
    #expect(
      config["ExposedPorts"] == [
        "3210/tcp": [:], "8001/udp": [:], "8002/udp": [:], "8901/tcp": [:], "8902/tcp": [:],
      ])
  }

  @Test(arguments: ["NONE", "CMD true"])
  func commitMergesOnlyTheLastHealthChangeWithTheOriginalProbe(_ command: String) throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.sourceImage([
      "Healthcheck": [
        "Test": ["CMD-SHELL", "false"], "Interval": 2_000_000_000, "Retries": 5,
        "Timeout": 4_000_000_000,
      ]
    ])
    let result = try fixture.invoke([
      "commit", "-c", "HEALTHCHECK --interval=10s CMD ignored", "-c", "HEALTHCHECK \(command)",
      "web", "test/image:service",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let check = try fixture.loadedConfiguration()["config"]["Healthcheck"]
    let expected: Value = command == "NONE" ? ["NONE"] : ["CMD-SHELL", "true"]
    #expect(check["Test"] == expected)
    #expect(check["Interval"] == 2_000_000_000)
    #expect(check["Retries"] == 5)
    #expect(check["Timeout"] == 4_000_000_000)
  }

  @Test func emptyEntrypointChangeKeepsTheOriginalCommand() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.sourceImage(["Entrypoint": ["tail"]])
    let result = try fixture.invoke([
      "commit", "-c", "ENTRYPOINT echo", "-c", "ENTRYPOINT []", "web", "test/image:service",
    ])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let config = try fixture.loadedConfiguration()["config"]
    #expect(config["Entrypoint"] == ["tail"])
    #expect(config["Cmd"] == ["-f", "/dev/null"])
  }

  @Test func commitRejectsCorruptSourceMetadataBeforePausing() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let hash = try fixture.read("source-manifest")
    try fixture.write("content/blobs/sha256/" + hash, "{}")
    let result = try fixture.invoke(["commit", "-m", "snapshot", "web", "test/image:metadata"])
    #expect(result.status != 0)
    #expect(!fixture.exists("signals") && !fixture.exists("loaded"))
  }

  @Test func metadataExportFailureRestoresTheGuestWithoutLoadingAnImage() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.write("export-failure")
    let result = try fixture.invoke(["commit", "--author=Example", "web", "test/image:metadata"])
    #expect(result.status == 36)
    #expect(try fixture.read("signals") == "STOP snapshot-web-1\nCONT snapshot-web-1\n")
    #expect(!fixture.exists("loaded"))
  }

  @Test func loadsTheExportedImageWhenResumeFails() throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    try fixture.write("resume-failure")
    let result = try fixture.invoke(["commit", "-m", "saved", "web", "test/image:metadata"])
    #expect(result.status == 38 && result.error.contains("unpause web"))
    #expect(try fixture.loadedImageName() == "docker.io/test/image:metadata")
    #expect(try fixture.loadedConfiguration()["history"].array.last?["comment"] == "saved")
    #expect(try fixture.invoke(["ps", "--status", "paused", "-q"]).output == "snapshot-web-1\n")
  }

  @Test(arguments: [
    "RUN false", "ENV", "ENV a=b broken", "EXPOSE abc", "VOLUME []",
    "EXPOSE 20-10", "EXPOSE 30-65536", "EXPOSE 1/unknown", "STOPSIGNAL BOGUS",
    "ONBUILD FROM alpine", "ONBUILD onbuild run true", "ONBUILD MAINTAINER name",
    "HEALTHCHECK NONE cmd", "HEALTHCHECK CMD", "HEALTHCHECK CMD []", "HEALTHCHECK CMD [42]",
    "HEALTHCHECK --interval=1ns CMD echo", "HEALTHCHECK --timeout=1d CMD echo",
    "HEALTHCHECK --retries=-1 CMD echo", "HEALTHCHECK --retries=1 --retries=2 CMD true",
    "HEALTHCHECK --unknown=1 CMD true", "HEALTHCHECK --timeout 2s CMD true",
    "CMD [42]", "WORKDIR", "USER", "LABEL =value", "CMD true\nRUN false",
  ])
  func rejectsInvalidChangesBeforePausing(_ change: String) throws {
    let fixture = try CommitFixture()
    defer { fixture.remove() }
    let result = try fixture.invoke(["commit", "-c", change, "web", "test/image:metadata"])
    #expect(result.status != 0 && result.error.contains("--change"))
    #expect(!fixture.exists("snapshot") && !fixture.exists("signals"))
  }
}

private struct CommitFixture {
  let directory: URL
  private let executable: URL

  init() throws {
    executable = try composeExecutable()
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("records"), withIntermediateDirectories: true)
    try write("compose.yaml", "services: {web: {image: 'alpine:3', network_mode: none}}\n")
    try write("container", Self.stub)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("container").path)
    try record(1)
    try sourceImage(["Labels": ["inherited": "yes"]])
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }

  func write(_ file: String, _ contents: String = "") throws {
    try Data(contents.utf8).write(to: directory.appendingPathComponent(file))
  }

  func read(_ file: String) throws -> String {
    try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
  }

  func exists(_ file: String) -> Bool {
    FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path)
  }

  func sourceImage(_ settings: Value) throws {
    let blobs = directory.appendingPathComponent("content/blobs/sha256")
    try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    let config: Value = ["config": settings]
    let json = try config.json()
    let hash = digest(json)
    try write("content/blobs/sha256/" + hash, json)
    let manifest: Value = [
      "schemaVersion": 2, "layers": [],
      "config": [
        "mediaType": "application/vnd.oci.image.config.v1+json",
        "digest": .string("sha256:" + hash), "size": .int(json.utf8.count),
      ],
    ]
    let bytes = try manifest.json()
    let id = digest(bytes)
    try write("content/blobs/sha256/" + id, bytes)
    try write("source-manifest", id)
  }

  func loadedImageName() throws -> String {
    let index = try Value.parseJSON(read("loaded/index.json"))
    let manifest = try #require(index["manifests"].array.first)
    return try #require(manifest["annotations"]["io.containerd.image.name"].string)
  }

  func loadedConfiguration() throws -> Value {
    func content(_ descriptor: Value) throws -> Value {
      let hash = try #require(descriptor["digest"].string).dropFirst("sha256:".count)
      let bytes = try read("loaded/blobs/sha256/" + hash)
      #expect(digest(bytes) == String(hash))
      #expect(bytes.utf8.count == descriptor["size"].int)
      return try Value.parseJSON(bytes)
    }
    let index = try Value.parseJSON(read("loaded/index.json"))
    let manifest = try content(#require(index["manifests"].array.first))
    return try content(manifest["config"])
  }

  func record(
    _ index: Int, state: String = "running", creationDate: String = "2026-01-01T00:00:00Z",
    destination: String? = nil
  ) throws {
    let id = "snapshot-web-\(index)"
    let record: Value = [
      "id": .string(id), "status": ["state": .string(state), "startedDate": .string(creationDate)],
      "configuration": [
        "creationDate": .string(creationDate),
        "image": ["reference": "alpine:3", "descriptor": ["digest": "sha256:fixture"]],
        "platform": ["os": "linux", "architecture": "arm64"],
        "initProcess": [
          "executable": "tail", "arguments": ["-f", "/dev/null"], "workingDirectory": "/app",
          "environment": ["KEEP=initial", "ORIGINAL=1"], "user": ["id": ["uid": 0, "gid": 0]],
        ],
        "labels": [
          Label.project: "snapshot", Label.service: "web", Label.number: .string(String(index)),
          Label.oneOff: "False", Label.hash: "fixture-hash",
        ],
      ],
    ]
    try write(destination ?? "records/\(id).json", record.json())
  }

  func invoke(_ arguments: [String]) throws -> (status: Int32, output: String, error: String) {
    try write("diagnostic")
    let error = try FileHandle(forWritingTo: directory.appendingPathComponent("diagnostic"))
    defer { try? error.close() }
    let child = Process()
    let output = Pipe()
    child.executableURL = executable
    child.currentDirectoryURL = directory
    child.arguments = ["-p", "snapshot", "-f", "compose.yaml"] + arguments
    child.environment = [
      "HOME": directory.path, "CFFIXED_USER_HOME": directory.path,
      "PATH": "\(directory.path):/usr/bin:/bin", "COMPOSE_EXECUTABLE": executable.path,
    ]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = error
    try child.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (child.terminationStatus, String(decoding: data, as: UTF8.self), try read("diagnostic"))
  }

  private static let stub = #"""
    #!/bin/sh
    set -eu
    case "$1" in
      list)
        printf '['
        comma=
        for file in records/*.json; do
          printf '%s' "$comma"
          sed "s/sha256:fixture/sha256:$(cat source-manifest)/g" "$file"
          comma=,
        done
        printf ']\n'
        ;;
      exec)
        for mode do :; done
        if [ "$mode" = freeze ] && [ -f replacement ]; then
          mv replacement records/snapshot-web-1.json
          rm -f snapshot-web-1.paused
        fi
        ;;
      kill)
        printf '%s %s\n' "$3" "$5" >> signals
        printf '%s\n' "$5"
        case "$3" in
          STOP) touch "$5.paused" ;;
          CONT) [ ! -f resume-failure ] || exit 38; rm -f "$5.paused" ;;
        esac
        ;;
      export)
        if [ -f export-failure ]; then echo 'export unavailable' >&2; exit 36; fi
        [ "$2" = "--output" ] && [ "$4" = -- ]
        state=running
        if [ -f "$5.paused" ]; then state=paused
        elif grep -q '"state":"stopped"' "records/$5.json"; then state=stopped; fi
        printf '%s %s\n' "$5" "$state" > snapshot
        if [ -f check-lock ]; then
          if "$COMPOSE_EXECUTABLE" -p snapshot -f compose.yaml unpause web 2> lock-error; then exit 39; fi
        fi
        if [ -f interrupt ]; then
          kill -s "$(cat interrupt)" "$PPID"
          exec /usr/bin/perl -MPOSIX -e 'alarm 5; POSIX::pause()'
        fi
        [ ! -f commit-failure ] || exit 37
        printf 'test filesystem' > "$3"
        ;;
      system)
        printf '{"paths":{"appRoot":"%s"}}\n' "$PWD"
        ;;
      image)
        [ "$2" = load ] || exit 62
        if [ -f resume-failure ]; then
          [ -f snapshot-web-1.paused ] && grep -qx 'CONT snapshot-web-1' signals
        fi
        mkdir -p loaded
        tar -xf "$4" -C loaded
        /usr/bin/perl -MJSON::PP -0777 -ne '
          print decode_json($_)->{manifests}[0]{annotations}{"io.containerd.image.name"}, "\n"
        ' loaded/index.json
        ;;
      *) exit 64 ;;
    esac
    """#
}
