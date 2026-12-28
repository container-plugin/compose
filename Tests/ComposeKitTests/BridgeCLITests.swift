import Darwin
import Foundation
import Testing

@testable import ComposeKit

struct BridgeCLITests {
  @Test func listsTransformersInDockerFormats() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let tags = ["docker.io/library/first:v1", "fixture/second:v2"]
    let inventory: Value = .array(
      tags.enumerated().map { index, tag in
        let digest = "sha256:" + String(repeating: "\(index + 1)", count: 64)
        return [
          "configuration": [
            "name": .string(tag), "descriptor": ["digest": .string(digest)],
          ],
          "variants": [
            [
              "config": ["config": ["Labels": ["com.docker.compose.bridge": "transformation"]]],
              "size": 1024,
            ]
          ],
        ]
      })
    try fixture.write("images.json", inventory.json())
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      test "$*" = 'image list --format json'
      exec cat images.json
      """#)
    let list = ["bridge", "transformations", "list"]
    let table = try fixture.succeed(list)
    #expect(
      table == """
        IMAGE ID            REPO                TAGS                SIZE
        111111111111        first               v1                  1.02kB
        222222222222        fixture/second      v2                  1.02kB

        """)
    for value in ["", "TABLE", "pretty"] {
      #expect(try fixture.succeed(list + ["--format=\(value)"]) == table)
    }

    let json = try Value.parseJSON(fixture.succeed(list + ["--format=JSON"]))
    #expect(json.array.flatMap { $0["RepoTags"].strings } == tags)
    let legacy = try fixture.succeed(list + ["--format={{json.}}"])
    let rows = try legacy.split(separator: "\n").map { try Value.parseJSON(String($0)) }
    #expect(rows == json.array)

    let quiet = try fixture.succeed(list + ["--quiet", "--format=invalid"])
    #expect(quiet == tags.joined(separator: "\n") + "\n")
    let invalid = try fixture.invoke(list + ["--format=invalid"])
    #expect(invalid.status != 0)
    #expect(invalid.output.isEmpty)
    try fixture.write("images.json", "[]")
    #expect(try fixture.succeed(list + ["--format=json"]) == "[]\n")
    #expect(try fixture.succeed(list + ["--format={{json.}}"]).isEmpty)
  }

  @Test(.serialized, arguments: ["convert", "create"])
  func stagedOutputReleasesHelpersAndRollsBackOnInterruption(_ command: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let files = FileManager.default
    let converts = command == "convert"
    let output = fixture.directory.appendingPathComponent("bridge-results/rendered")
    let parent = output.deletingLastPathComponent()
    let temporary = fixture.directory.appendingPathComponent("tmp")
    for directory in [parent, temporary] {
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    if converts {
      try fixture.write(
        "compose.yaml",
        """
        services:
          app:
            image: alpine:3
            environment: {BRIDGE_TEST_VALUE: private-fixture-value}
        """)
      try fixture.write("bridge-results/rendered/manifest.yaml", "previous output\n")
    }
    try fixture.write(
      "container",
      #"""
      #!/usr/bin/perl
      use strict;
      use warnings;
      use Fcntl qw(O_RDWR);
      use File::Path qw(make_path);
      use IO::Socket::INET;
      if ($ARGV[0] eq 'image' && $ARGV[1] eq 'inspect') {
        printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]', 1;
        exit;
      }
      my ($input, $output);
      if ($ARGV[0] eq 'run') {
        for my $argument (@ARGV) {
          $input = $+{source} if $argument =~ /\A(?<source>.+):\/in:ro\z/;
          $output = $+{source} if $argument =~ /\A(?<source>.+):\/out\z/;
        }
        open my $model, '<', "$input/compose.yaml" or die $!;
        die 'missing private fixture value' unless grep /private-fixture-value/, <$model>;
        $output .= '/manifest.yaml';
      } elsif ($ARGV[0] eq 'build' && $ARGV[2] =~ /\Atype=local,dest=(?<export>.+)\z/) {
        my $export = $+{export};
        make_path("$export/templates");
        $output = "$export/templates/example";
      } else {
        die 'unexpected container arguments';
      }
      open my $result, '>', $output or die $!;
      print $result "new output\n";
      close $result or die $!;

      my $control = $ENV{BRIDGE_CONTROL};
      my $leader = $$;
      alarm 20;
      my $helper = fork // die $!;
      if ($helper) {
        sysopen my $gate, "$control/leader", O_RDWR or die $!;
        my $status = <$gate>;
        exit($status =~ /\A\d+\n\z/ ? int($status) : 0);
      }
      alarm 20;
      my $listener = fork // die $!;
      if ($listener) {
        waitpid($listener, 0);
        exit;
      }
      alarm 20;
      sysopen my $gate, "$control/listener", O_RDWR or die $!;
      my $server = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1
      ) or die $!;
      open my $ready, '>', "$control/ready.new" or die $!;
      print $ready join(' ', $server->sockport(), $leader, getppid(), $$), "\n";
      close $ready or die $!;
      rename "$control/ready.new", "$control/ready" or die $!;
      scalar <$gate>;
      """#)
    let arguments =
      converts
      ? ["bridge", "convert", "--output", output.path, "--yes"]
      : ["bridge", "transformations", "create", "--from", "fixture-transformer", output.path]
    let peerInput = Pipe()
    let peer = Process()
    peer.executableURL = URL(fileURLWithPath: "/bin/cat")
    peer.standardInput = peerInput
    peer.standardOutput = FileHandle.nullDevice
    try peer.run()
    defer {
      try? peerInput.fileHandleForWriting.close()
      peer.waitUntilExit()
    }
    for status: Int32 in [29, 130, 143, 0] {
      let control = fixture.directory.appendingPathComponent("control-\(status)")
      let ready = control.appendingPathComponent("ready")
      let leader = control.appendingPathComponent("leader")
      let listener = control.appendingPathComponent("listener")
      try files.createDirectory(at: control, withIntermediateDirectories: false)
      try #require(mkfifo(leader.path, 0o600) == 0)
      try #require(mkfifo(listener.path, 0o600) == 0)
      let releaseFD = open(leader.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
      try #require(releaseFD >= 0)
      let release = FileHandle(fileDescriptor: releaseFD, closeOnDealloc: true)
      defer {
        closeFixturePipe(leader)
        closeFixturePipe(listener)
      }
      let child = Process()
      child.executableURL = try composeExecutable()
      child.currentDirectoryURL = fixture.directory
      child.arguments = arguments
      child.environment = [
        "PATH": "\(fixture.directory.path):/usr/bin:/bin",
        "HOME": fixture.directory.path,
        "CFFIXED_USER_HOME": fixture.directory.path,
        "TMPDIR": temporary.path,
        "BRIDGE_CONTROL": control.path,
      ]
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      let exited = DispatchSemaphore(value: 0)
      child.terminationHandler = { _ in exited.signal() }
      try child.run()
      defer {
        if child.isRunning {
          kill(child.processIdentifier, SIGKILL)
          child.waitUntilExit()
        }
      }
      let poll = DispatchSemaphore(value: 0)
      let readyDeadline = DispatchTime.now() + .seconds(5)
      while !files.fileExists(atPath: ready.path), child.isRunning,
        DispatchTime.now() < readyDeadline
      {
        _ = poll.wait(timeout: .now() + .milliseconds(20))
      }
      try #require(files.fileExists(atPath: ready.path))
      let fields = try String(contentsOf: ready, encoding: .utf8).split(
        whereSeparator: \.isWhitespace)
      let port = try #require(fields.first.flatMap { UInt16($0) })
      let pids = fields.dropFirst().compactMap { pid_t($0) }
      try #require(port > 0 && fields.count == 4 && Set(pids).count == 3)
      try #require(pids.allSatisfy { $0 > 1 && kill($0, 0) == 0 })

      let socketFD = socket(AF_INET, SOCK_STREAM, 0)
      try #require(socketFD >= 0)
      defer { close(socketFD) }
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = port.bigEndian
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      func bindListener() -> Int32 {
        withUnsafePointer(to: &address) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
      try #require(bindListener() == -1 && errno == EADDRINUSE)
      try #require(child.isRunning && peer.isRunning)
      if status == 130 || status == 143 {
        try #require(kill(child.processIdentifier, status == 130 ? SIGINT : SIGTERM) == 0)
      } else {
        try release.write(contentsOf: Data("\(status)\n".utf8))
      }
      try #require(exited.wait(timeout: .now() + .seconds(6)) == .success)
      #expect(child.terminationReason == .exit && child.terminationStatus == status)
      let workersDeadline = DispatchTime.now() + .seconds(2)
      func workersExited() -> Bool {
        pids.allSatisfy { kill($0, 0) == -1 && errno == ESRCH }
      }
      while !workersExited(), DispatchTime.now() < workersDeadline {
        _ = poll.wait(timeout: .now() + .milliseconds(20))
      }
      #expect(workersExited(), "Bridge helpers still alive: \(pids)")
      #expect(bindListener() == 0)
      #expect(peer.isRunning)
      let expected = converts || status == 0 ? ["rendered"] : []
      #expect(try files.contentsOfDirectory(atPath: parent.path) == expected)
      #expect(try files.contentsOfDirectory(atPath: temporary.path).isEmpty)
      if converts || status == 0 {
        let path = converts ? "manifest.yaml" : "templates/example"
        let contents = try String(contentsOf: output.appendingPathComponent(path), encoding: .utf8)
        #expect(contents == (status == 0 ? "new output\n" : "previous output\n"))
      }
    }
  }

  enum ConversionInput: CaseIterable, Sendable {
    case nestedInclude, extends, config, secret, projectEnvironment, includeEnvironment
    case serviceEnvironment, labels, symlinkToInput, symlinkInOutput
  }

  @Test(arguments: ConversionInput.allCases)
  func conversionProtectsConsumedInputFromApprovedReplacement(_ source: ConversionInput) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let files = FileManager.default
    let output = "rendered"
    let allowedOutput = "rendered-copy"
    try fixture.write("\(output)/previous.yaml", "previous output\n")
    try fixture.write("\(allowedOutput)/previous.yaml", "previous output\n")
    let service = """
      services:
        app:
          image: alpine:3
          env_file:
            - path: rendered-copy/absent.env
              required: false

      """
    let location: String
    let contents: String
    let model: String
    var flags: [String] = []
    switch source {
    case .nestedInclude:
      location = "rendered/included.yaml"
      contents = "services: {included: {image: 'alpine:3'}}\n"
      try fixture.write("layer.yaml", "include: [rendered/included.yaml]\n")
      model = service + "include: [layer.yaml]\n"
    case .extends:
      location = "rendered/base.yaml"
      contents = "services: {base: {image: 'alpine:3'}}\n"
      model = service + "    extends: {file: rendered/base.yaml, service: base}\n"
    case .config, .symlinkToInput, .symlinkInOutput:
      location = source == .config ? "rendered/source.cfg" : "input.cfg"
      contents = "fixture config\n"
      let file: String
      switch source {
      case .symlinkToInput:
        try fixture.write("rendered/source.cfg", contents)
        try files.createSymbolicLink(
          atPath: fixture.directory.appendingPathComponent(location).path,
          withDestinationPath: "rendered/source.cfg")
        file = location
      case .symlinkInOutput:
        try fixture.write("resources/source.cfg", contents)
        try files.createSymbolicLink(
          atPath: fixture.directory.appendingPathComponent("rendered/resources").path,
          withDestinationPath: "../resources")
        try files.createSymbolicLink(
          atPath: fixture.directory.appendingPathComponent(location).path,
          withDestinationPath: "rendered/resources/source.cfg")
        file = location
      default:
        file = location
      }
      model =
        service + """
              configs: [payload]
          configs:
            payload: {file: \(file)}
          """
    case .secret:
      location = "rendered/source.secret"
      contents = "fixture secret\n"
      model =
        service + """
              secrets: [payload]
          secrets:
            payload: {file: rendered/source.secret}
          """
    case .projectEnvironment:
      location = "rendered/project.env"
      contents = "FIXTURE_VALUE=project\n"
      model = service
      flags = ["--env-file", location]
    case .includeEnvironment:
      location = "rendered/include.env"
      contents = "FIXTURE_VALUE=include\n"
      try fixture.write("layer.yaml", "services: {included: {image: 'alpine:3'}}\n")
      model = service + "include: [{path: layer.yaml, env_file: rendered/include.env}]\n"
    case .serviceEnvironment:
      location = "rendered/service.env"
      contents = "FIXTURE_VALUE=service\n"
      model = service + "      - path: rendered/service.env\n"
    case .labels:
      location = "rendered/service.labels"
      contents = "fixture.label=service\n"
      model = service + "    label_file: rendered/service.labels\n"
    }
    if source != .symlinkToInput && source != .symlinkInOutput {
      try fixture.write(location, contents)
    }
    try fixture.write("compose.yaml", model)
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      case "$1:${2-}" in
        image:inspect)
          printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]\n' 1
          ;;
        run:*)
          touch transformer-started
          for argument in "$@"; do
            case "$argument" in
              *:/out) printf 'generated\n' > "${argument%:/out}/manifest.yaml" ;;
            esac
          done
          ;;
        *) exit 92 ;;
      esac
      """#)

    let command = flags + ["bridge", "convert", "--yes", "--output"]
    let result = try fixture.invoke(command + [output])
    #expect(result.status != 0)
    #expect(result.error.contains("refusing to replace"))
    let started = fixture.directory.appendingPathComponent("transformer-started")
    #expect(!files.fileExists(atPath: started.path))
    let existing = fixture.directory.appendingPathComponent("\(output)/previous.yaml")
    #expect(try String(contentsOf: existing, encoding: .utf8) == "previous output\n")
    let input = fixture.directory.appendingPathComponent(location)
    #expect(try String(contentsOf: input, encoding: .utf8) == contents)
    let entries = try files.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!entries.contains { $0.hasPrefix(".compose-bridge-") })

    let allowed = try fixture.invoke(command + [allowedOutput])
    try #require(allowed.status == 0, Comment(rawValue: allowed.error))
    #expect(files.fileExists(atPath: started.path))
    let generated = fixture.directory.appendingPathComponent("\(allowedOutput)/manifest.yaml")
    #expect(try String(contentsOf: generated, encoding: .utf8) == "generated\n")
    #expect(
      !files.fileExists(
        atPath: fixture.directory.appendingPathComponent(
          "\(allowedOutput)/previous.yaml"
        ).path))
    #expect(try String(contentsOf: input, encoding: .utf8) == contents)
  }

  @Test func conversionAllowsADotDotSymlinkThroughTheOutputDirectory() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("rendered/previous.yaml", "previous output\n")
    try fixture.write("source.cfg", "bridge-config-through-output\n")
    let input = fixture.directory.appendingPathComponent("input.cfg")
    try FileManager.default.createSymbolicLink(
      atPath: input.path, withDestinationPath: "rendered/../source.cfg")
    try fixture.write(
      "compose.yaml",
      """
      services: {app: {image: alpine:3, configs: [payload]}}
      configs: {payload: {file: input.cfg}}
      """)
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      case "$1:${2-}" in
        image:inspect)
          printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]\n' 1
          ;;
        run:*)
          for argument in "$@"; do
            case "$argument" in
              *:/in:ro) input=${argument%:/in:ro} ;;
              *:/out) output=${argument%:/out} ;;
            esac
          done
          cp "$input/compose.yaml" "$output/manifest.yaml"
          ;;
        *) exit 92 ;;
      esac
      """#)

    let result = try fixture.invoke(["bridge", "convert", "--yes", "--output", "rendered"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let output = fixture.directory.appendingPathComponent("rendered")
    let manifest = try String(
      contentsOf: output.appendingPathComponent("manifest.yaml"), encoding: .utf8)
    #expect(manifest.contains("bridge-config-through-output"))
    #expect(try String(contentsOf: input, encoding: .utf8) == "bridge-config-through-output\n")
    #expect(
      !FileManager.default.fileExists(atPath: output.appendingPathComponent("previous.yaml").path))
  }

  @Test func conversionExposesPortsFromTheSelectedImagePlatform() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        arm:
          image: fixture-image
          platform: linux/arm64
          expose: ["7000"]
          ports: ["19000:9000"]
        x86:
          image: fixture-image
          platform: linux/amd64
          expose: ["7100"]
          ports: ["19100:9100"]
      """)
    try fixture.write(
      "image.json",
      """
      [{
        "configuration": {"descriptor": {"digest": "sha256:\(String(repeating: "1", count: 64))"}},
        "variants": [
          {
            "platform": {"os": "linux", "architecture": "amd64"},
            "config": {"config": {"ExposedPorts": {"9090/udp": {}}}}
          },
          {
            "platform": {"os": "linux", "architecture": "arm64", "variant": "v8"},
            "config": {"config": {"ExposedPorts": {"8080/tcp": {}}}}
          }
        ]
      }]
      """)
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      case "$1:${2-}:${3-}" in
        image:inspect:fixture-image) exec cat image.json ;;
        run:*)
          input='' output=''
          while [ "$#" -gt 1 ]; do
            if [ "$1" = --volume ]; then
              case "$2" in
                *:/in:ro) input=${2%:/in:ro} ;;
                *:/out) output=${2%:/out} ;;
              esac
              shift
            fi
            shift
          done
          test -n "$input" && test -n "$output" || exit 91
          exec cp "$input/compose.yaml" "$output/compose.yaml"
          ;;
        *) exit 92 ;;
      esac
      """#)
    let result = try fixture.invoke(["bridge", "convert", "--output", "rendered"])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let generated = fixture.directory.appendingPathComponent("rendered/compose.yaml")
    let yaml = try String(contentsOf: generated, encoding: .utf8)
    let model = try #require(ComposeYAML.parse(yaml).first)
    #expect(model["services"]["arm"]["expose"] == ["7000", "8080", "9000"])
    #expect(model["services"]["x86"]["expose"] == ["7100", "9090", "9100"])
  }

  @Test(arguments: [
    ("plain", "fixture-transformer"), ("equals=only", "fixture-transformer"),
    (#"colon: comma, 'single' "double""#, "fixture-transformer"), ("default", ""),
  ])
  func createsTransformerInDestinationParent(_ parent: String, _ source: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let files = FileManager.default
    let working = fixture.directory.appendingPathComponent(parent.contains(",") ? "cwd,=" : "cwd")
    let temporary = fixture.directory.appendingPathComponent("tmp,=")
    let outputParent = working.appendingPathComponent(parent)
    for directory in [temporary, outputParent] {
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let output = outputParent.appendingPathComponent("custom")
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      test "$#" -eq 4
      test "$1" = build
      test "$2" = --output
      case "$3" in
        type=local,dest=*) destination=${3#type=local,dest=} ;;
        *) exit 91 ;;
      esac
      case "$destination" in ''|*,*|*=*) exit 91 ;; esac
      stage=$(cd "$(dirname "$destination")" && pwd -P)
      parent=$(cd "$BRIDGE_OUTPUT_PARENT" && pwd -P)
      case "$stage" in "$parent"/*) ;; *) exit 92 ;; esac
      test ! -e "$destination"
      grep -Fq "COPY --from=$BRIDGE_SOURCE /templates/ /templates/" "$4/Dockerfile"
      mkdir -p "$destination/templates"
      printf 'fixture template\n' > "$destination/templates/example"
      exit "${BRIDGE_BUILD_STATUS:-0}"
      """#)
    let arguments = [
      "bridge", "transformations", "create", "--from=\(source)", "\(parent)/custom",
    ]
    var environment = [
      "TMPDIR": temporary.path,
      "BRIDGE_OUTPUT_PARENT": outputParent.path,
      "BRIDGE_SOURCE": source.isEmpty ? "docker/compose-bridge-kubernetes" : source,
      "BRIDGE_BUILD_STATUS": "29",
    ]
    let failed = try fixture.invoke(arguments, environment: environment, in: working)
    #expect(failed.status == 29, Comment(rawValue: failed.error))
    #expect(try files.contentsOfDirectory(atPath: outputParent.path).isEmpty)

    environment.removeValue(forKey: "BRIDGE_BUILD_STATUS")
    let created = try fixture.invoke(arguments, environment: environment, in: working)
    try #require(created.status == 0, Comment(rawValue: created.error))
    #expect(created.output.contains("Transformer created in "))
    let template = output.appendingPathComponent("templates/example")
    #expect(try String(contentsOf: template, encoding: .utf8) == "fixture template\n")
    let dockerfile = output.appendingPathComponent("Dockerfile")
    let recipe = try String(contentsOf: dockerfile, encoding: .utf8)
    #expect(recipe.contains("COPY templates /templates"))
    #expect(try files.contentsOfDirectory(atPath: outputParent.path) == ["custom"])
  }

  @Test(
    arguments: [
      nil, "", "templates with spaces", #"templates: 'single' "double""#,
      #"templates, equals= 'single' "double""#,
    ] as [String?])
  func conversionMountsInputsReadOnly(templates: String?) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    if let templates, !templates.isEmpty {
      try fixture.write("\(templates)/overlap/template.txt", "fixture template\n")
    }
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      case "$1:${2-}" in
        image:inspect)
          printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]\n' 1
          ;;
        run:*)
          printf '%s\0' "$@" > bridge-args
          input='' output='' templates=''
          while [ "$#" -gt 1 ]; do
            case "$1" in
              --volume)
                case "$2" in
                  *:/in:ro) input=${2%:/in:ro} ;;
                  *:/out) output=${2%:/out} ;;
                  *:/templates:ro) templates=${2%:/templates:ro} ;;
                  *) exit 91 ;;
                esac
                shift
                ;;
              --mount)
                source=${2#type=bind,source=}
                case "$source" in
                  *,target=/in,readonly) input=${source%,target=/in,readonly} ;;
                  *,target=/out) output=${source%,target=/out} ;;
                  *,target=/templates,readonly) templates=${source%,target=/templates,readonly} ;;
                  *) exit 91 ;;
                esac
                shift
                ;;
            esac
            shift
          done
          test -f "$input/compose.yaml"
          test -d "$output"
          printf 'generated\n' > "$output/manifest.yaml"
          if [ -n "$templates" ]; then
            cat "$templates/overlap/template.txt" >> "$output/manifest.yaml"
          fi
          ;;
        *) exit 92 ;;
      esac
      """#)
    if let templates, !templates.isEmpty {
      let overlap = "\(templates)/overlap"
      let result = try fixture.invoke(
        ["bridge", "convert", "--templates", templates, "--output", overlap, "--yes"])
      #expect(result.status != 0)
      #expect(result.error.contains("refusing to replace"))
      let started = fixture.directory.appendingPathComponent("bridge-args")
      #expect(!FileManager.default.fileExists(atPath: started.path))
      let input = fixture.directory.appendingPathComponent("\(overlap)/template.txt")
      #expect(try String(contentsOf: input, encoding: .utf8) == "fixture template\n")
    }
    let hasColon = templates?.contains(":") == true
    let output = hasColon ? "output: with spaces/rendered" : "rendered"
    let command = ["bridge", "convert", "--output", output]
    let result = try fixture.invoke(
      command + (templates.map { ["--templates=\($0)"] } ?? []),
      environment: hasColon ? ["LICENSE_AGREEMENT": "true"] : [:])
    try #require(result.status == 0, Comment(rawValue: result.error))
    let data = try Data(contentsOf: fixture.directory.appendingPathComponent("bridge-args"))
    let arguments = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    #expect(arguments.last == "docker/compose-bridge-kubernetes")
    #expect(arguments.contains("LICENSE_AGREEMENT=true") == hasColon)
    let generated = fixture.directory.appendingPathComponent("\(output)/manifest.yaml")
    let expected = templates?.isEmpty == false ? "generated\nfixture template\n" : "generated\n"
    #expect(try String(contentsOf: generated, encoding: .utf8) == expected)
  }

  @Test func conversionWithCombinedDelimitersPreparesTheTransformerBeforeNativeLaunch() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let templates = #"templates: comma, equals= 'single' "double""#
    try fixture.write("\(templates)/template.txt", "fixture template\n")
    try fixture.write("rendered/manifest.yaml", "previous output\n")
    try fixture.write(
      "container",
      #"""
      #!/bin/sh
      set -eu
      case "$1:${2-}:${3-}" in
        image:inspect:fixture-transformer)
          printf 'Error: image not found: fixture-transformer\n' >&2
          exit 1
          ;;
        image:inspect:*)
          printf '[{"configuration":{"descriptor":{"digest":"sha256:%064d"}},"variants":[]}]\n' 1
          ;;
        image:pull:fixture-transformer) exit 29 ;;
        *) exit 92 ;;
      esac
      """#)
    let result = try fixture.invoke([
      "bridge", "convert", "--templates", templates, "--output", "rendered", "--yes",
      "--transformation", "fixture-transformer",
    ])
    #expect(result.status == 29)
    let existing = fixture.directory.appendingPathComponent("rendered/manifest.yaml")
    #expect(try String(contentsOf: existing, encoding: .utf8) == "previous output\n")
    let entries = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
    #expect(!entries.contains { $0.hasPrefix(".compose-bridge-") })
  }
}
