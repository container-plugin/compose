import Foundation
import Testing

@testable import ComposeKit

struct ProjectLayersCLITests {
  @Test func overrideOfEnclosingMappingPreservesAssignmentOrder() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write(
      "compose.yaml",
      """
      services:
        app:
          image: busybox
          environment: [OLD=base]
          labels: [old=base]
          build: {context: ., args: [OLD=base]}
          networks: [net]
      networks:
        net: {labels: [old=base]}
      """)
    try fixture.write(
      "replace.yaml",
      """
      services: !override
        app:
          image: busybox
          environment: [Z=z, A=a]
          labels: [z=z, a=a]
          build: {context: ., args: [Z=z, A=a]}
          networks: [net]
      networks:
        net: !override {labels: [z=z, a=a]}
      """)
    try fixture.write(
      "add.yaml",
      """
      services:
        app:
          environment: {C: c}
          build: !override {context: ., args: [C=c, B=b]}
          networks: [net]
      networks:
        net: {labels: {c: c}}
      """)
    let model = try Value.parseJSON(
      fixture.succeed([
        "-p", "probe", "-f", "compose.yaml", "-f", "replace.yaml", "-f", "add.yaml",
        "config", "--format=json", "--no-interpolate", "--no-normalize",
      ]))
    let app = model["services"]["app"]
    #expect(app["environment"] == ["Z=z", "A=a", "C=c"])
    #expect(app["labels"] == ["z=z", "a=a"])
    #expect(app["build"]["args"] == ["C=c", "B=b"])
    #expect(model["networks"]["net"]["labels"] == ["z=z", "a=a", "c=c"])
  }

  @Test func normalizesNumericAssignmentValues() throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    let source = """
      services:
        app:
          image: alpine
          environment: &values
            LARGE: 1000000000.0
            FRACTION: -1000000.25
            SMALL: 0.00001
            INTEGER: 1000000000
            TEXT: '1000000000'
          labels: *values
          annotations: *values
          sysctls: *values
          build: {args: *values, labels: *values}
          deploy: {labels: *values}
      """
    try fixture.write("compose.yaml", source)
    try fixture.write(
      "canonical.yaml",
      source
        .replacingOccurrences(of: "1000000000.0", with: "'1e+09'")
        .replacingOccurrences(of: "-1000000.25", with: "'-1.00000025e+06'")
        .replacingOccurrences(of: "0.00001", with: "'1e-05'"))
    let expected: Value = [
      "LARGE": "1e+09", "FRACTION": "-1.00000025e+06", "SMALL": "1e-05",
      "INTEGER": "1000000000", "TEXT": "1000000000",
    ]
    for format in ["json", "yaml"] {
      let model = try render(in: fixture.directory, format: format)
      let app = model["services"]["app"]
      for assignments in [
        app["environment"], app["labels"], app["annotations"], app["sysctls"],
        app["build"]["args"], app["build"]["labels"], app["deploy"]["labels"],
      ] {
        #expect(assignments == expected)
      }
    }
    let numericHash = try fixture.succeed(["-p", "probe", "config", "--hash", "*"])
    let canonicalHash = try fixture.succeed([
      "-p", "probe", "-f", "canonical.yaml", "config", "--hash", "*",
    ])
    #expect(numericHash.hasPrefix("app "))
    #expect(numericHash == canonicalHash)
  }

  @Test(arguments: ["json", "yaml"])
  func mergesLayeredAssignmentsByTheFirstEqualsSign(_ format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          environment: &base {A: first, A1: second, 'MODE=old': stale, NUMBER: 1000000.0}
          labels: *base
          annotations: *base
          sysctls: *base
          build: {args: *base, labels: *base}
          deploy: {labels: *base}
      """, to: "base.yaml", in: directory)
    try write(
      """
      services:
        app:
          environment: &override {MODE: 'new=value', 'SPEC=part': rest}
          labels: *override
          annotations: *override
          sysctls: *override
          build: {args: *override, labels: *override}
          deploy: {labels: *override}
      """, to: "override.yaml", in: directory)
    let files = ["base.yaml", "override.yaml"]
    for flags in [[], ["--no-interpolate"], ["--no-interpolate", "--no-normalize"]] {
      let model = try render(in: directory, files: files, format: format, flags: flags)
      let app = model["services"]["app"]
      let expected: Value =
        flags.isEmpty
        ? [
          "A": "first", "A1": "second", "MODE": "new=value", "NUMBER": "1e+06",
          "SPEC": "part=rest",
        ]
        : ["A1=second", "A=first", "MODE=new=value", "NUMBER=1e+06", "SPEC=part=rest"]
      for settings in [
        app["environment"], app["labels"], app["annotations"], app["sysctls"],
        app["build"]["args"], app["build"]["labels"], app["deploy"]["labels"],
      ] {
        #expect(settings == expected)
      }
    }
  }

  @Test(arguments: ["json", "yaml"])
  func mergesIPAMPoolsAfterEachFile(_ format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {web: {image: alpine, networks: [office]}}
      networks:
        office:
          ipam:
            config:
              - {subnet: 10.0.0.0/24, gateway: 10.0.0.1}
              - {subnet: 10.1.0.0/24}
      """, to: "base.yaml", in: directory)
    let first: Value = ["subnet": "10.0.0.0/24", "gateway": "10.0.0.1"]
    let second: Value = ["subnet": "10.1.0.0/24"]
    let ipv6: Value = ["subnet": "fd23:ee81:54ae::/64"]
    let files = ["base.yaml", "overlay.yaml"]
    let overlay = "networks: {office: {ipam: {config: "
    for (pools, expected) in [
      ("[{subnet: 'fd23:ee81:54ae::/64'}]", Value.array([first, second, ipv6])),
      (
        "[{subnet: 10.1.0.0/24, gateway: 10.1.0.1}]",
        [first, ["subnet": "10.1.0.0/24", "gateway": "10.1.0.1"]]
      ),
      (
        "[{subnet: 10.0.0.0/24, ip_range: 10.0.0.128/25}, {subnet: 'fd23:ee81:54ae::/64'}]",
        [
          ["subnet": "10.0.0.0/24", "gateway": "10.0.0.1", "ip_range": "10.0.0.128/25"],
          second, ipv6,
        ]
      ),
      (
        "[{subnet: 10.0.0.0/24, gateway: !reset null}, {subnet: 10.0.0.0/24, ip_range: 10.0.0.128/25}]",
        [["subnet": "10.0.0.0/24", "ip_range": "10.0.0.128/25"], second]
      ),
      (
        "[{subnet: !override 10.0.0.0/24, ip_range: 10.0.0.128/25}]",
        [
          ["subnet": "10.0.0.0/24", "gateway": "10.0.0.1", "ip_range": "10.0.0.128/25"],
          second,
        ]
      ),
      (
        "[!override {subnet: 10.0.0.0/24, ip_range: 10.0.0.128/25}]",
        [["subnet": "10.0.0.0/24", "ip_range": "10.0.0.128/25"], second]
      ),
      (
        "[!override {subnet: 'fd23:ee81:54ae::/64'}]",
        [first, second, ipv6]
      ),
      ("[{}]", [first, second, [:]]),
      ("[]", [first, second]),
      ("[!reset {}]", [first, second]),
      ("[!reset {}, {subnet: 'fd23:ee81:54ae::/64'}]", [first, second, ipv6]),
      ("!reset []", .null),
      ("!override [{subnet: 10.1.0.0/24}]", [second]),
    ] {
      try write(overlay + pools + "}}}", to: "overlay.yaml", in: directory)
      for flags in [[], ["--no-interpolate"]] {
        let output = try render(in: directory, files: files, format: format, flags: flags)
        #expect(output["networks"]["office"]["ipam"]["config"] == expected)
      }
    }
    for invalid in ["[null]", "null", "[!override []]"] {
      try write(overlay + invalid + "}}}", to: "overlay.yaml", in: directory)
      #expect(try config(in: directory, files: files, format: format).status != 0)
    }

    try write(
      """
      services: {web: {image: alpine, networks: [office]}}
      networks: {office: {ipam: {config: []}}}
      """, to: "base.yaml", in: directory)
    try write(overlay + "[{subnet: 10.1.0.0/24}]}}}", to: "overlay.yaml", in: directory)
    let result = try render(in: directory, files: files, format: format)
    #expect(result["networks"]["office"]["ipam"]["config"] == [second])
  }

  @Test(arguments: ["json", "yaml"])
  func rendersTypedResourceOptionsAndRawDeclarations(_ format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        web:
          image: alpine
          networks: [net, empty]
          volumes: [data:/data]
          configs: [defaults]
          secrets: [token]
      networks:
        net:
          ipam:
            driver: ""
            options: {}
            config:
              - {subnet: 10.1.0.0/24, gateway: "", ip_range: "", aux_addresses: {}}
              - {subnet: 10.1.0.0/24}
        empty: {ipam: {config: []}}
      volumes:
        data: {driver: "", driver_opts: {}, labels: {v: 1.0, literal: "1.0"}}
      configs:
        defaults: {file: ./defaults, labels: [], name: "", template_driver: ""}
      secrets:
        token: {file: ./token, labels: {}, driver: "", driver_opts: {}}
      """, to: "compose.yaml", in: directory)
    let rendered = try render(in: directory, format: format)
    let pool: Value = ["subnet": "10.1.0.0/24"]
    #expect(rendered["networks"]["net"]["ipam"] == ["config": [pool, pool]])
    #expect(rendered["networks"]["empty"]["ipam"] == (format == "json" ? [:] : .null))
    let data = rendered["volumes"]["data"]
    #expect(data["labels"] == ["v": "1", "literal": "1.0"])
    #expect(data["driver"].isNull)
    #expect(data["driver_opts"].isNull)
    let token = rendered["secrets"]["token"]
    #expect(token["driver"].isNull && token["driver_opts"].isNull && token["labels"].isNull)
    let defaults = rendered["configs"]["defaults"]
    #expect(
      defaults["labels"].isNull && defaults["template_driver"].isNull && defaults["name"].isNull)

    let raw = try render(in: directory, format: format, flags: ["--no-interpolate"])
    #expect(raw["configs"]["defaults"]["name"] == "")
    #expect(raw["networks"]["empty"]["ipam"]["config"] == [])
    #expect(raw["networks"]["net"]["ipam"]["options"] == [:])
    #expect(raw["volumes"]["data"]["driver"] == "")
    #expect(raw["secrets"]["token"]["driver_opts"] == [:])
  }

  @Test(arguments: ["json", "yaml"])
  func preservesEmptyAndNullResourceDeclarationsWithoutInterpolation(_ format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {app: {image: alpine, networks: [blank], volumes: [blank:/data]}}
      networks: {blank: null, empty: {}}
      volumes: {blank: null, empty: {}}
      configs: {}
      secrets: {}
      """, to: "compose.yaml", in: directory)
    let unnormalized = try render(
      in: directory, format: format, flags: ["--no-interpolate", "--no-normalize"])
    let normalized = try render(in: directory, format: format, flags: ["--no-interpolate"])
    for kind in ["networks", "volumes"] {
      #expect(unnormalized[kind] == ["blank": .null, "empty": [:]])
      #expect(
        normalized[kind] == [
          "blank": ["name": "cc19-config_blank"], "empty": ["name": "cc19-config_empty"],
        ])
    }
    for model in [unnormalized, normalized] {
      #expect(model["configs"] == [:])
      #expect(model["secrets"] == [:])
      #expect(model.object["models"] == nil)
    }
    let typed = try render(in: directory, format: format)
    #expect(typed["networks"]["blank"]["name"] == "cc19-config_blank")
    #expect(typed["volumes"]["blank"]["name"] == "cc19-config_blank")
    #expect(typed.object["configs"] == nil && typed.object["secrets"] == nil)
  }

  @Test(arguments: ["json", "yaml"])
  func rendersResourceLabelListsWithEmptyKeys(_ format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          networks: [front]
          volumes: [disk:/data]
          configs: [settings]
          secrets: [token]
      networks: {front: {labels: ['=first', '=last']}}
      volumes: {disk: {labels: ['=disk']}}
      configs: {settings: {content: host, labels: {numeric: 1.0}}}
      secrets: {token: {file: ./token, labels: ['']}}
      """, to: "compose.yaml", in: directory)
    try write(
      """
      configs: {settings: {labels: ['=file']}}
      """, to: "override.yaml", in: directory)
    let files = ["compose.yaml", "override.yaml"]
    let typed = try render(in: directory, files: files, format: format)
    #expect(typed["networks"]["front"]["labels"] == ["": "last"])
    #expect(typed["volumes"]["disk"]["labels"] == ["": "disk"])
    #expect(typed["configs"]["settings"]["labels"] == ["": "file", "numeric": "1"])
    #expect(typed["secrets"]["token"]["labels"] == ["": ""])
    let raw = try render(in: directory, files: files, format: format, flags: ["--no-interpolate"])
    #expect(raw["networks"]["front"]["labels"] == ["=last"])
    #expect(raw["configs"]["settings"]["labels"] == ["numeric=1", "=file"])
  }

  @Test(arguments: ["json", "yaml"])
  func stringifiesFloatingResourceLabelsAndDriverOptions(_ format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {app: {image: alpine, networks: [front], volumes: [disk:/data]}}
      networks:
        front:
          labels:
            large: 1000000.0
            integer: 1000000
            literal: '1000000.0'
            unvalued: null
            flag: true
          driver_opts: {large: 1000000.0, decimal: 1.25}
      volumes:
        disk:
          driver_opts: {negative: -1200000.25, large: 10000000000.0, small: 0.000001}
      """, to: "compose.yaml", in: directory)
    let output = try render(in: directory, format: format)
    let network = output["networks"]["front"]
    #expect(
      network["labels"] == [
        "large": "1e+06", "integer": "1000000", "literal": "1000000.0",
        "unvalued": "", "flag": "true",
      ])
    #expect(network["driver_opts"] == ["large": "1e+06", "decimal": "1.25"])
    #expect(
      output["volumes"]["disk"]["driver_opts"] == [
        "negative": "-1.20000025e+06", "large": "1e+10", "small": "1e-06",
      ])
  }

  @Test(arguments: ["logging", "ulimits"])
  func rejectsNullOverridesOfLoggingAndUlimitEntries(_ field: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let logging = field == "logging"
    let base = logging ? "{driver: local}" : "{nofile: 100}"
    let invalid = logging ? "null" : "{nofile: null}"
    let reset = logging ? "!reset null" : "{nofile: !reset null}"
    try write(
      "services: {app: {image: alpine, \(field): \(base)}}", to: "compose.yaml", in: directory)
    try write(
      "services: {app: {\(field): \(invalid)}}", to: "overlay.yaml", in: directory)

    let files = ["compose.yaml", "overlay.yaml"]
    let result = try config(in: directory, files: files)
    #expect(result.status == 1)
    #expect(result.error.contains(logging ? "logging" : "nofile"))

    try write("services: {app: {\(field): \(reset)}}", to: "overlay.yaml", in: directory)
    let service = try render(in: directory, files: files)["services"]["app"]
    #expect(service[field].isNull)
  }

  @Test(arguments: [[], ["--no-interpolate"], ["--no-normalize"]])
  func mergesJobSchedulesWithCanonicalEntriesFromEarlierFiles(_ flags: [String]) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      jobs:
        report:
          image: alpine
          triggers:
            manual: true
            schedule: ["0 3 * * *", {cron: "0 4 * * *", timezone: UTC}]
      """, to: "base.yaml", in: directory)
    try write(
      """
      jobs:
        report:
          triggers:
            schedule: ["0 3 * * *", {cron: "0 5 * * *", concurrency: queue}]
      """, to: "middle.yaml", in: directory)
    try write(
      """
      jobs:
        report:
          triggers:
            schedule: [{cron: "0 4 * * *", timezone: UTC}]
      """, to: "last.yaml", in: directory)

    let project = try render(
      in: directory, files: ["base.yaml", "middle.yaml", "last.yaml"], flags: flags)
    #expect(project["jobs"]["report"]["triggers"]["manual"] == true)
    #expect(
      project["jobs"]["report"]["triggers"]["schedule"] == [
        ["cron": "0 3 * * *"],
        ["cron": "0 4 * * *", "timezone": "UTC"],
        ["cron": "0 3 * * *"],
        ["cron": "0 5 * * *", "concurrency": "queue"],
      ])
  }

  @Test(arguments: ["json", "yaml"])
  func configOmitsEmptyScheduleStringsAfterMerging(format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      jobs:
        report:
          image: alpine
          triggers:
            schedule: [{cron: "0 5 * * *"}]
      """, to: "base.yaml", in: directory)
    try write(
      """
      jobs:
        report:
          triggers:
            schedule:
              - {cron: "0 5 * * *", timezone: ""}
              - {cron: "", timezone: "", x-note: keep}
      """, to: "overlay.yaml", in: directory)

    let files = ["base.yaml", "overlay.yaml"]
    let cron: Value = ["cron": "0 5 * * *"]
    let extensionOnly: Value = format == "yaml" ? ["x-note": "keep"] : [:]
    for flags in [[], ["--no-normalize"]] {
      let project = try render(in: directory, files: files, format: format, flags: flags)
      #expect(
        project["jobs"]["report"]["triggers"]["schedule"] == .array([cron, cron, extensionOnly]))
    }
    for flags in [["--no-interpolate"], ["--no-interpolate", "--no-normalize"]] {
      let project = try render(in: directory, files: files, format: format, flags: flags)
      #expect(
        project["jobs"]["report"]["triggers"]["schedule"] == [
          cron, ["cron": "0 5 * * *", "timezone": ""],
          ["cron": "", "timezone": "", "x-note": "keep"],
        ])
    }
  }

  @Test(arguments: ["json", "yaml"])
  func configKeepsJobAndInitModelsAndOmitsEmptyOptions(format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          pre_start:
            - command: [prepare]
              models: {setup: {model_var: "", endpoint_var: SETUP_URL}}
      jobs:
        backup:
          image: alpine
          triggers: {manual: true}
          models: [worker]
      models:
        setup: {model: ai/init, context_size: 0, runtime_flags: []}
        worker: {model: ai/job, context_size: 512}
        unused: {model: ai/unused}
      """, to: "compose.yaml", in: directory)
    let project = try render(in: directory, format: format)
    #expect(
      project["models"] == [
        "setup": ["model": "ai/init"], "worker": ["model": "ai/job", "context_size": 512],
      ])
    let step = try #require(project["services"]["app"]["pre_start"].array.first)
    #expect(step["models"] == ["setup": ["endpoint_var": "SETUP_URL"]])
    #expect(project["jobs"]["backup"]["models"] == ["worker": .null])
    let raw = try render(in: directory, format: format, flags: ["--no-interpolate"])
    #expect(raw["models"]["setup"]["context_size"] == 0)
    #expect(raw["models"]["setup"]["runtime_flags"] == .array([]))
    #expect(raw["models"]["unused"]["model"] == "ai/unused")
  }

  @Test(arguments: ["json", "yaml"])
  func configKeepsResourcesUsedOnlyByInitSteps(format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          pre_start:
            - command: [prepare]
              volumes: [seed:/data]
              networks: [setup]
              configs: [settings]
              secrets: [token]
        other:
          image: alpine
          pre_start: [{command: [other], volumes: [unused:/work]}]
      volumes: {seed: {name: persisted}, unused: {}}
      networks: {setup: {external: true}}
      configs: {settings: {content: ready}}
      secrets: {token: {file: token}}
      """, to: "compose.yaml", in: directory)
    let project = try render(in: directory, format: format, flags: ["app"])
    #expect(project["volumes"]["seed"]["name"] == "persisted")
    #expect(project["volumes"]["unused"].isNull)
    #expect(project["networks"]["setup"]["external"] == true)
    #expect(project["configs"]["settings"]["content"] == "ready")
    #expect(project["secrets"]["token"]["file"].string?.hasSuffix("/token") == true)
  }

  @Test(arguments: ["volumes: [missing:/data]", "volumes: [cache:/data], tmpfs: [/data]"])
  func checksVolumesInJobsAndInitSteps(_ declaration: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for (owner, body) in [
      ("backup", "jobs: {backup: {image: alpine, triggers: {manual: true}, \(declaration)}}"),
      (
        "app", "services: {app: {image: alpine, pre_start: [{command: [prepare], \(declaration)}]}}"
      ),
    ] {
      try write("volumes: {cache: {}}\n" + body, to: "compose.yaml", in: directory)
      let invalid = try config(in: directory)
      #expect(invalid.status == 1)
      #expect(invalid.error.contains(owner))
      #expect(invalid.error.contains(declaration.contains("missing") ? "missing" : "/data"))
      #expect(try config(in: directory, flags: ["--no-consistency"]).status == 0)
    }
  }

  @Test(arguments: ["json", "yaml"])
  func resetsAndOverridesIndividualHostAndBuildContextEntries(format: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          extra_hosts:
            remove.test: [192.0.2.1, 192.0.2.2]
            replace.test: 192.0.2.3
            keep.test: 192.0.2.4
          build:
            context: .
            extra_hosts: [remove.test=192.0.2.5, replace.test=192.0.2.6]
            additional_contexts: [remove.test=./old, replace.test=./old, keep.test=./keep]
      """, to: "base.yaml", in: directory)
    try write(
      """
      services:
        app:
          extra_hosts: [remove.test=192.0.2.7, keep.test=192.0.2.8]
          build:
            additional_contexts: {middle: ./middle}
      """, to: "middle.yaml", in: directory)
    try write(
      """
      services:
        app:
          extra_hosts:
            remove.test: !reset null
            absent.test: !reset null
            replace.test: !override [192.0.2.9, 192.0.2.10]
          build:
            extra_hosts: {remove.test: !reset null, replace.test: !override 192.0.2.11}
            additional_contexts: {remove.test: !reset null, replace.test: !override ./new}
      """, to: "last.yaml", in: directory)
    let files = ["base.yaml", "middle.yaml", "last.yaml"]
    let app = try render(in: directory, files: files, format: format)["services"]["app"]
    #expect(
      app["extra_hosts"] == [
        "keep.test=192.0.2.4", "keep.test=192.0.2.8", "replace.test=192.0.2.10",
        "replace.test=192.0.2.9",
      ])
    #expect(app["build"]["extra_hosts"] == ["replace.test=192.0.2.11"])
    let contexts = app["build"]["additional_contexts"]
    #expect(Set(contexts.object.keys) == ["keep.test", "middle", "replace.test"])
    #expect(contexts["replace.test"].string?.hasSuffix("/new") == true)
    let raw = try render(in: directory, files: files, format: format, flags: ["--no-interpolate"])
    #expect(
      raw["services"]["app"]["extra_hosts"] == [
        "keep.test=192.0.2.4", "keep.test=192.0.2.8", "replace.test=192.0.2.9",
        "replace.test=192.0.2.10",
      ])
  }

  @Test(arguments: [
    "configs: {bad: {labels: [a=b]}}",
    "secrets: {bad: {}}",
    "configs: {bad: {file: config, content: inline}}",
    "secrets: {bad: {file: secret, environment: TOKEN}}",
    "secrets: {bad: {external: true, file: secret, environment: TOKEN}}",
  ])
  func validatesFileSourcesBeforeFilteringResources(_ declaration: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      "services: {app: {image: alpine}}\n\(declaration)", to: "compose.yaml", in: directory)
    for flags in [[], ["--no-consistency"], ["--no-interpolate"]] {
      let result = try config(in: directory, flags: flags)
      #expect(result.status == 1)
      #expect(result.error.contains("bad"))
    }
  }

  @Test func preservesRawResourceFlagsAndLabelSyntaxAcrossOverrides() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {app: {image: alpine, networks: [front]}}
      networks:
        front: {labels: {b: old, a: unchanged}, external: false}
      volumes:
        data: {external: $EXTERNAL_VOLUME}
      configs:
        msg: {external: $EXTERNAL_CONFIG}
      secrets:
        token: {external: $EXTERNAL_SECRET}
      """, to: "compose.yaml", in: directory)
    try write(
      """
      networks: {front: {labels: [b=new, c=last]}}
      volumes: {cache: {labels: [one, two=2, one=1]}}
      """, to: "override.yaml", in: directory)
    for format in ["yaml", "json"] {
      let model = try render(
        in: directory, files: ["compose.yaml", "override.yaml"], format: format,
        flags: ["--no-interpolate"])
      #expect(model["networks"]["front"]["external"] == false)
      #expect(model["networks"]["front"]["labels"] == ["a=unchanged", "b=new", "c=last"])
      #expect(model["volumes"]["cache"]["labels"] == ["one", "two=2", "one=1"])
      #expect(model["volumes"]["data"]["external"] == "$EXTERNAL_VOLUME")
      #expect(model["configs"]["msg"]["external"] == "$EXTERNAL_CONFIG")
      #expect(model["secrets"]["token"]["external"] == "$EXTERNAL_SECRET")
    }
    #expect(try config(in: directory, flags: ["--no-consistency"]).status == 1)
  }

  @Test func initStepsInheritOnlyTheWorkloadsNetworks() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          networks: []
          pre_start:
            - {image: helper, networks: [back]}
            - {image: helper, network_mode: none}
        db:
          provider: {type: cloud}
          pre_start:
            - {image: helper}
            - {image: helper, networks: []}
      networks: {back: {}}
      """, to: "compose.yaml", in: directory)
    for flags in [[], ["--no-interpolate"], ["--no-normalize"]] {
      let services = try render(in: directory, flags: flags)["services"]
      let steps = services["app"]["pre_start"].array
      try #require(steps.count == 2)
      let normalized = !flags.contains("--no-normalize")
      #expect(
        steps[0]["networks"] == (normalized ? ["default": .null, "back": .null] : ["back": .null]))
      #expect(steps[1]["networks"] == (normalized ? ["default": .null] : .null))
      #expect(steps[1]["network_mode"] == "none")
      let provider = services["db"]["pre_start"].array
      try #require(provider.count == 2)
      #expect(provider[0].object["networks"] == nil)
      #expect(provider[1]["networks"] == (flags.contains("--no-interpolate") ? [:] : .null))
    }
  }

  @Test func mergesInitAnnotationsAndSysctlsInDeclarationOrder() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          annotations: [z=old, x=first]
          sysctls: {net.core.somaxconn: 42, net.ipv4.tcp_syncookies: 1}
          pre_start:
            - annotations: {z: new, a: added}
              sysctls: [net.core.somaxconn=128, net.ipv4.ip_forward=1]
            - command: [inspect]
      """, to: "compose.yaml", in: directory)
    for format in ["json", "yaml"] {
      let model = try render(in: directory, format: format, flags: ["--no-interpolate"])
      let steps = model["services"]["app"]["pre_start"].array
      try #require(steps.count == 2)
      #expect(steps[0]["annotations"] == ["z=new", "x=first", "a=added"])
      #expect(
        steps[0]["sysctls"]
          == ["net.core.somaxconn=128", "net.ipv4.tcp_syncookies=1", "net.ipv4.ip_forward=1"])
      #expect(steps[1]["annotations"] == ["z=old", "x=first"])
      #expect(steps[1]["sysctls"] == ["net.core.somaxconn": 42, "net.ipv4.tcp_syncookies": 1])
    }
    let resolved = try render(in: directory)
    let step = try #require(resolved["services"]["app"]["pre_start"].array.first)
    #expect(step["annotations"] == ["z": "new", "x": "first", "a": "added"])
    #expect(step["sysctls"]["net.core.somaxconn"] == "128")
  }

  @Test func rendersInitMountsWithoutNormalizingWorkloadTargetsTwice() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          pull_policy: if_not_present
          group_add: [100, staff]
          umask: "0027"
          volumes: [{type: volume, target: ""}]
          pre_start:
            - command: [prepare]
              per_replica: false
              volumes:
                - {type: volume, target: /scratch/../work}
                - {type: volume, source: data}
            - command: [check]
              pull_policy: if_not_present
      volumes: {data: {}}
      """, to: "compose.yaml", in: directory)
    for flags in [[], ["--no-interpolate"]] {
      let raw = !flags.isEmpty
      let app = try render(in: directory, flags: flags)["services"]["app"]
      #expect(app["volumes"].array.first?["target"] == ".")
      #expect(app["group_add"] == (raw ? [100, "staff"] : ["100", "staff"]))
      #expect(app["umask"] == (raw ? "0027" : 23))
      let steps = app["pre_start"].array
      try #require(steps.count == 2)
      #expect(steps[0]["per_replica"] == (raw ? false : .null))
      #expect(steps[0]["umask"] == app["umask"])
      #expect(steps[0]["group_add"] == app["group_add"])
      #expect(steps[0]["pull_policy"] == "missing")
      #expect(steps[1]["pull_policy"] == "if_not_present")
      #expect(steps[0]["volumes"].array.map { $0["target"] } == ["/scratch/../work", .null])
    }
  }

  @Test func rendersDistinctInheritedInitMountEntriesAfterAnOverride() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          configs: [{source: "$CONFIG_BASE", target: /work}, identical]
          secrets: [{source: "$SECRET_BASE", target: /work}]
          devices: ["$DEVICE_BASE:/dev/fixture:rw"]
          tmpfs: ["/scratch:size=$TMPFS_BASE"]
          pre_start:
            - volumes: [{type: bind, target: /work}]
      """, to: "compose.yaml", in: directory)
    try write(
      """
      services:
        app:
          pre_start: !override
            - configs: [{source: "$CONFIG_HOOK", target: /work}, {source: identical}]
              secrets: [{source: "$SECRET_HOOK", target: /work}]
              devices: ["$DEVICE_HOOK:/dev/fixture:rw"]
              tmpfs: ["/scratch:size=$TMPFS_HOOK"]
      """, to: "overlay.yaml", in: directory)

    let raw = try render(
      in: directory, files: ["compose.yaml", "overlay.yaml"], flags: ["--no-interpolate"])
    let steps = raw["services"]["app"]["pre_start"].array
    try #require(steps.count == 1)
    let hook = steps[0]
    #expect(hook["volumes"].isNull)
    #expect(
      hook["configs"].array.map { $0["source"] } == ["$CONFIG_BASE", "identical", "$CONFIG_HOOK"])
    #expect(hook["secrets"].array.map { $0["source"] } == ["$SECRET_BASE", "$SECRET_HOOK"])
    #expect(hook["devices"].array.map { $0["source"] } == ["$DEVICE_BASE", "$DEVICE_HOOK"])
    #expect(hook["tmpfs"] == ["/scratch:size=$TMPFS_BASE", "/scratch:size=$TMPFS_HOOK"])
  }

  @Test func initInheritanceKeepsDistinctEntriesAtTheSameTargetInTheTypedModel() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          devices: ['/dev/a:/guest:rw']
          configs: [first]
          secrets: [first]
          dns_opt: ['ndots=1']
          pre_start:
            - devices:
                - {source: /dev/a, target: /guest, permissions: rw}
                - '/dev/b:/guest:ro'
              configs: [{source: second, target: /first}]
              secrets:
                - {source: first, target: /run/secrets/first}
                - {source: second, target: /run/secrets/first}
              dns_opt: ['ndots=2']
      configs: {first: {file: ./one}, second: {file: ./two}}
      secrets: {first: {file: ./one}, second: {file: ./two}}
      """, to: "compose.yaml", in: directory)
    for flags in [[], ["--no-interpolate"]] {
      let model = try render(in: directory, files: ["compose.yaml"], flags: flags)
      let hook = try #require(model["services"]["app"]["pre_start"].array.first)
      #expect(hook["devices"].array.map { $0["source"] } == ["/dev/a", "/dev/b"])
      #expect(hook["configs"].array.map { $0["source"] } == ["first", "second"])
      #expect(hook["secrets"].array.map { $0["source"] } == ["first", "second"])
      #expect(hook["dns_opt"] == ["ndots=1", "ndots=2"])
    }
  }

  @Test func anUnresolvedHookFieldDoesNotHideABindError() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          pre_start: [{command: ["$CMD"], volumes: [{type: bind, target: /work}]}]
      """, to: "compose.yaml", in: directory)
    let rejected = try config(in: directory, flags: ["--no-interpolate"])
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("source"))
    let model = try render(in: directory, flags: ["--no-interpolate", "--no-path-resolution"])
    let hook = try #require(model["services"]["app"]["pre_start"].array.first)
    #expect(hook["image"] == "alpine")
    #expect(hook["command"] == ["$CMD"])
  }

  @Test func preservesUninterpolatedBuildAndWatchFields() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          build:
            context: ""
            dockerfile: ""
            target: ""
            no_cache: false
            privileged: "false"
            pull: false
            additional_contexts: []
            ssh: {default: null, signing: ""}
          logging: {driver: "", options: {}}
          develop:
            watch: [{action: rebuild, path: ./src, include: [], ignore: []}]
        empty: {image: alpine, develop: {watch: []}}
      """, to: "compose.yaml", in: directory)
    let services = try render(in: directory)["services"]
    #expect(services["app"]["build"] == ["ssh": ["default", "signing="]])
    #expect(services["app"]["logging"] == [:])
    let rule = try #require(services["app"]["develop"]["watch"].array.first)
    #expect(rule.object["include"] == nil && rule.object["ignore"] == nil)
    #expect(services["empty"]["develop"] == [:])
    let raw = try render(in: directory, flags: ["--no-interpolate"])["services"]
    #expect(
      raw["app"]["build"] == [
        "context": "", "dockerfile": "", "target": "", "no_cache": false,
        "privileged": "false", "pull": false, "additional_contexts": [:],
        "ssh": ["default": .null, "signing": ""],
      ])
    #expect(raw["empty"]["develop"]["watch"] == [])
    let rawRule = try #require(raw["app"]["develop"]["watch"].array.first)
    #expect(rawRule["include"] == [] && rawRule["ignore"] == [])
  }

  @Test func additionalBuildContextsRequireAssignmentsAfterInterpolation() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      "services: {app: {image: alpine, build: {additional_contexts: {one: ./one}}}}",
      to: "compose.yaml", in: directory)
    try write(
      "services: {app: {build: {additional_contexts: [two=./two, '$UNSET']}}}",
      to: "override.yaml", in: directory)
    let files = ["compose.yaml", "override.yaml"]
    for flags in [[], ["--no-normalize"], ["--no-consistency"]] {
      let result = try config(in: directory, files: files, flags: flags)
      #expect(result.status == 1)
      #expect(result.error.contains("additional_contexts"))
    }
    let raw = try render(
      in: directory, files: files, flags: ["--no-interpolate", "--no-path-resolution"])
    #expect(
      raw["services"]["app"]["build"]["additional_contexts"] == [
        "one=./one", "two=./two", "$UNSET",
      ])
    try write(
      "services: {app: {build: {additional_contexts: [one=./new, two=./two]}}}",
      to: "override.yaml", in: directory)
    let project = try render(in: directory, files: files, flags: ["--no-path-resolution"])
    #expect(
      project["services"]["app"]["build"]["additional_contexts"] == [
        "one": "./new", "two": "./two",
      ])
  }

  @Test func keepsNetworkNamesWithAnExtensionPrefix() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {x-app: {image: alpine, networks: [x-network]}}
      networks: {x-network: {}}
      """, to: "compose.yaml", in: directory)
    let project = try render(in: directory)
    #expect(project["services"]["x-app"]["networks"] == ["x-network": .null])
    #expect(project["networks"]["x-network"]["name"] == "cc19-config_x-network")
  }

  @Test func castsResourceFlagsOnlyWithInterpolation() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {app: {image: alpine, networks: [front, back]}}
      networks:
        front: {external: 'y'}
        back: {external: {name: existing}}
      """, to: "compose.yaml", in: directory)
    let raw = try render(in: directory, flags: ["--no-interpolate"])["networks"]
    #expect(raw["front"] == ["external": "y", "name": "front"])
    #expect(raw["back"] == ["external": true, "name": "existing"])
    let typed = try render(in: directory)["networks"]
    #expect(typed["front"] == ["external": true, "ipam": [:], "name": "front"])
    #expect(typed["back"] == ["external": true, "ipam": [:], "name": "existing"])
    for flag in ["'1'", "1", "''", "invalid"] {
      try write(
        "services: {app: {image: alpine}}\nnetworks: {front: {external: \(flag)}}",
        to: "compose.yaml", in: directory)
      #expect(try config(in: directory).status == 1)
    }
  }

  @Test func expandsExternalMappingsEvenWhenNormalizationIsDisabled() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services: {app: {image: alpine}}
      networks: {front: {external: {name: "$NETWORK"}, labels: [a=b]}}
      volumes: {data: {external: {}}}
      secrets: {token: {external: {name: vault}, name: vault}}
      configs: {settings: {external: {name: shared}}}
      """, to: "compose.yaml", in: directory)
    for format in ["json", "yaml"] {
      let model = try render(
        in: directory, format: format, flags: ["--no-interpolate", "--no-normalize"])
      #expect(
        model["networks"]["front"] == ["name": "$NETWORK", "external": true, "labels": ["a=b"]])
      #expect(model["volumes"]["data"] == ["external": true])
      #expect(model["secrets"]["token"] == ["external": true, "name": "vault"])
      #expect(model["configs"]["settings"] == ["external": true, "name": "shared"])
    }
  }

  @Test func expandsDeprecatedResourceNamesBeforeMergingTheNextLayer() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let files = ["compose.yaml", "override.yaml"]
    try write(
      """
      services: {app: {image: alpine, volumes: ["data:/work"]}}
      volumes: {data: {external: {name: shared}}}
      """, to: files[0], in: directory)
    try write("volumes: {data: {external: false}}", to: files[1], in: directory)
    let merged = try render(in: directory, files: files)
    #expect(merged["volumes"]["data"] == ["name": "shared"])
    let raw = try render(
      in: directory, files: files, flags: ["--no-interpolate", "--no-normalize"])
    #expect(raw["volumes"]["data"] == ["name": "shared", "external": false])
    try write("volumes: {data: {external: {name: other}}}", to: files[1], in: directory)
    for flags in [[], ["--variables"], ["--no-interpolate", "--no-normalize"]] {
      let result = try config(in: directory, files: files, flags: flags)
      #expect(result.status == 1)
      #expect(result.error.contains("external.name conflict"))
    }
  }

  @Test(arguments: [
    "networks: {unused: {external: {name: one}, name: two}}",
    "volumes: {unused: {external: true, labels: [a=b]}}",
    "volumes: {unused: {external: {name: disk}, driver: local}}",
    "configs: {unused: {external: {name: one}, name: two}}",
    "secrets: {unused: {external: {name: one}, name: two}}",
  ])
  func checksExternalDeclarationsBeforeResourceFiltering(_ declaration: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      "services: {app: {image: alpine}}\n\(declaration)", to: "compose.yaml", in: directory)
    for flags in [[], ["--no-consistency"], ["--no-interpolate", "--no-normalize"]] {
      let result = try config(in: directory, flags: flags)
      #expect(result.status == 1)
      #expect(result.error.contains("unused"))
    }
  }

  @Test func rawEnvironmentResolutionPrecedesInitInheritance() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          environment: {COMPOSE_PROJECT_NAME: null, UNSET: null}
          pre_start:
            - command: [first]
            - environment: [COMPOSE_PROJECT_NAME, MODE=a, MODE=b]
        helper:
          image: busybox
          pre_start:
            - environment: [COMPOSE_PROJECT_NAME, MODE=a, MODE=b]
              labels: [key=one, key=two]
              annotations: [key=one, key=two]
              sysctls: [key=one, key=two]
            - environment: []
        listed:
          image: alpine
          environment: [COMPOSE_PROJECT_NAME, UNSET]
      """, to: "compose.yaml", in: directory)
    for format in ["json", "yaml"] {
      for normalize in [true, false] {
        let flags = ["--no-interpolate"] + (normalize ? [] : ["--no-normalize"])
        let services = try render(in: directory, format: format, flags: flags)["services"]
        let app = services["app"]
        let projectName: Value = normalize ? "cc19-config" : .null
        #expect(app["environment"] == ["COMPOSE_PROJECT_NAME": projectName, "UNSET": .null])
        #expect(services["listed"]["environment"] == ["COMPOSE_PROJECT_NAME=cc19-config", "UNSET"])
        let steps = app["pre_start"].array
        try #require(steps.count == 2)
        #expect(steps[0].object["environment"] == (normalize ? app["environment"] : nil))
        let declarations: Value = ["COMPOSE_PROJECT_NAME", "MODE=a", "MODE=b"]
        #expect(
          steps[1]["environment"]
            == (normalize ? ["COMPOSE_PROJECT_NAME", "UNSET", "MODE=b"] : declarations))
        let helpers = services["helper"]["pre_start"].array
        try #require(helpers.count == 2)
        #expect(helpers[0]["environment"] == declarations)
        for field in ["labels", "annotations", "sysctls"] {
          #expect(helpers[0][field] == ["key=one", "key=two"])
        }
        #expect(helpers[1]["environment"] == .array([]))
      }
    }
  }

  @Test func emptyRawDeclarationsDependOnFormatAndNormalization() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          environment: []
          build: {args: [UNSET]}
          pre_start: [{command: [prepare]}]
      """, to: "compose.yaml", in: directory)
    for format in ["json", "yaml"] {
      let flags = ["--no-interpolate"]
      let raw = try render(in: directory, format: format, flags: flags)["services"]["app"]
      let expected: Value = format == "json" ? .null : .array([])
      #expect(raw.object["environment"] == expected)
      #expect(raw["build"].object["args"] == expected)
      let step = try #require(raw["pre_start"].array.first)
      #expect(step["environment"] == .array([]))
      let direct = try render(
        in: directory, format: format, flags: flags + ["--no-normalize"])["services"]["app"]
      #expect(direct["environment"] == .array([]))
      #expect(direct["build"]["args"] == ["UNSET"])
    }
  }

  @Test func preservesEmptyListsAndPathsInTheUninterpolatedModel() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          ports: []
          profiles: []
          expose: []
          depends_on: []
          pre_start: []
          post_start: []
          pre_stop: []
          links: []
          external_links: []
          environment: []
          env_file: [{path: "", required: false}]
      """, to: "compose.yaml", in: directory)
    let raw = try render(in: directory, flags: ["--no-interpolate"])["services"]["app"]
    for key in [
      "ports", "profiles", "expose", "pre_start", "post_start", "pre_stop", "links",
      "external_links",
    ] {
      #expect(raw[key] == .array([]))
    }
    #expect(raw["depends_on"] == .object([:]))
    #expect(raw.object["environment"] == .null)
    #expect(raw["env_file"] == [["path": "", "required": false]])
    let saved = try render(in: directory, flags: ["--no-env-resolution"])["services"]["app"]
    #expect(saved["env_file"] == [["required": false]])
    let resolved = try render(in: directory)["services"]["app"]
    #expect(resolved.object["ports"] == nil)
    #expect(resolved.object["env_file"] == nil)
  }

  @Test func onlyRequiresABindSourceDuringPathResolution() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          volumes: [{type: bind, target: /one}, {type: bind, source: "", target: /two}]
      """, to: "compose.yaml", in: directory)
    let relative = ["--no-path-resolution"]
    let service = try render(in: directory, flags: relative)["services"]["app"]
    #expect(
      service["volumes"] == [
        ["type": "bind", "target": "/one"], ["type": "bind", "target": "/two"],
      ])
    let raw = try render(in: directory, flags: relative + ["--no-interpolate"])
    #expect(raw["services"]["app"]["volumes"].array.last?["source"] == "")
    #expect(try config(in: directory).status == 1)
  }

  @Test func rendersLongPublishedPortsWithoutAllocatingThem() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          ports:
            - {target: 80, published: "example.com:8080"}
            - {target: 81, published: 65536}
            - {target: 82, published: ""}
      """, to: "compose.yaml", in: directory)
    let typed = try render(in: directory)["services"]["app"]["ports"]
    #expect(typed.array.map { $0["published"] } == ["example.com:8080", "65536", .null])
    let raw = try render(in: directory, flags: ["--no-interpolate"])["services"]["app"]["ports"]
    #expect(raw.array.map { $0["published"] } == ["example.com:8080", 65536, ""])
    for port in ["'example.com:8080:80'", "{target: 80, host_ip: ''}"] {
      try write(
        "services: {app: {image: alpine, ports: [\(port)]}}", to: "compose.yaml", in: directory)
      #expect(try config(in: directory).status == 1)
    }
  }

  @Test func matchesPortBindingsBeforeConvertingTheirPublishedValues() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          ports:
            - "8080:80"
            - {target: 80, published: 8080, name: numeric}
            - {target: 80, published: "8080", protocol: TCP, name: uppercase}
            - {target: "80", published: "8080", name: text}
      """, to: "compose.yaml", in: directory)
    for format in ["json", "yaml"] {
      let typed = try render(in: directory, format: format)["services"]["app"]["ports"].array
      #expect(typed.map { $0["name"] } == ["text", "numeric", "uppercase"])
      #expect(typed.map { $0["protocol"] } == ["tcp", "tcp", "TCP"])
      #expect(typed.allSatisfy { $0["target"] == 80 && $0["published"] == "8080" })
      let model = try render(in: directory, format: format, flags: ["--no-interpolate"])
      let raw = model["services"]["app"]["ports"].array
      #expect(raw.map { $0["name"] } == [.null, "numeric", "uppercase", "text"])
      #expect(raw.map { $0["published"] } == ["8080", 8080, "8080", "8080"])
      #expect(raw.map { $0["target"] } == [80, 80, 80, "80"])
    }
  }

  @Test func rawShortPortIdentityStaysLiteralWhenExpansionFails() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          ports:
            - "8080:80"
            - "0.0.0.0:8080:80/tcp"
            - {target: 80, published: "8080", name: named}
            - "$PORT"
      """, to: "compose.yaml", in: directory)
    let model = try render(in: directory, flags: ["--no-interpolate"])
    #expect(
      model["services"]["app"]["ports"] == [
        "8080:80",
        ["target": 80, "published": "8080", "protocol": "tcp", "mode": "ingress", "name": "named"],
        "$PORT",
      ])
  }

  @Test func preservesUnparsedShortPortsAndLongFormDefaultsWithoutInterpolation() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          ports: ['8080:80', '$PORT', {target: '81', published: 8081, name: ''}]
          build: {context: ., ssh: ['$SSH']}
      """, to: "compose.yaml", in: directory)
    let raw = try render(in: directory, flags: ["--no-interpolate"])["services"]["app"]
    #expect(
      raw["ports"] == [
        "8080:80", "$PORT",
        ["mode": "ingress", "protocol": "tcp", "target": "81", "published": 8081, "name": ""],
      ])
    #expect(raw["build"]["ssh"].strings == [directory.resolvingSymlinksInPath().path + "/$SSH"])
  }

  @Test(arguments: [
    "{target: 80, published: 'example.com:8080'}", "{target: 80, published: 65536}",
    "{target: 65536}", "{target: 0}", "{target: 4294967297}",
  ])
  func refusesUnusablePortBindingsBeforeLaunch(_ port: String) throws {
    let fixture = try EnvironmentControlsFixture()
    defer { fixture.remove() }
    try fixture.write("compose.yaml", "services: {app: {image: alpine, ports: [\(port)]}}")
    _ = try fixture.succeed(["config", "--format=json"])
    let run = try fixture.invoke(["--dry-run", "create"])
    #expect(run.status == 1)
    #expect(run.error.contains("ports[0]"))
  }

  @Test(arguments: ["include", "extends"])
  func overridesInheritedEnvFileBeforeResolvingPaths(_ source: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      """
      services:
        app:
          image: alpine
          env_file: missing.env
          build:
            context: .
            ssh: [default, signing=./keys/signing]
          develop:
            watch: [{action: rebuild, path: ./src}]
      """, to: "component/template.yaml", in: directory)
    let document =
      source == "include"
      ? """
      include: [component/template.yaml]
      services:
        app:
          env_file: [{path: PATH, required: false}]
          develop:
            watch: [{action: rebuild, path: component/src}]
      """
      : """
      services:
        app:
          extends: {file: component/template.yaml, service: app}
          env_file: [{path: PATH, required: false}]
          develop:
            watch: [{action: rebuild, path: component/src}]
      """
    try write(
      document.replacingOccurrences(of: "PATH", with: "component/missing.env"),
      to: "compose.yaml", in: directory)

    for format in ["json", "yaml"] {
      let service = try render(in: directory, format: format)["services"]["app"]
      #expect(service["image"] == "alpine")
      #expect(service.object["environment"] == nil)
      #expect(service["develop"]["watch"].array.count == 1)
      #expect(
        service["build"]["ssh"]
          == ["default", .string("signing=\(directory.path)/component/keys/signing")])
    }

    let relative = try render(
      in: directory, flags: ["--no-env-resolution", "--no-path-resolution"])
    #expect(
      relative["services"]["app"]["env_file"] == [
        ["path": "component/missing.env", "required": false]
      ])
    #expect(
      relative["services"]["app"]["build"]["ssh"] == ["default", "signing=component/keys/signing"])

    try write(
      document.replacingOccurrences(of: "PATH", with: "./component/missing.env"),
      to: "compose.yaml", in: directory)
    let rejected = try config(in: directory)
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("missing.env"))
  }

  @Test func retainsAnExplicitlyAbsoluteIncludeProjectDirectory() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = directory.appendingPathComponent("project")
    try write(
      "include: [{path: component/template.yaml, project_directory: \(project.path)}]",
      to: "compose.yaml", in: directory)
    try write(
      """
      services:
        app:
          image: alpine
          build: .
          env_file: included.env
          volumes: ['./input:/data']
      """, to: "component/template.yaml", in: directory)
    try write("SOURCE=project", to: "project/included.env", in: directory)

    let service = try render(
      in: directory, flags: ["--no-path-resolution", "--no-env-resolution"])["services"]["app"]
    #expect(service["env_file"].array.first?["path"] == .string(project.path + "/included.env"))
    #expect(service["build"]["context"] == .string(project.path))
    #expect(service["volumes"].array.first?["source"] == .string(project.path + "/input"))
  }

  @Test func retainsRepeatedLabelFilesWhenMergingLayers() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write("MODE=first\n", to: "first.labels", in: directory)
    try write("MODE=second\n", to: "second.labels", in: directory)
    try write("SEEN=${MODE}\n", to: "third.labels", in: directory)
    try write(
      """
      services:
        app:
          image: alpine
          label_file: [first.labels, second.labels, first.labels]
      """, to: "compose.yaml", in: directory)
    try write(
      "services: {app: {label_file: [second.labels, third.labels]}}",
      to: "override.yaml", in: directory)

    let layers = ["compose.yaml", "override.yaml"]
    let service = try render(
      in: directory, files: layers, flags: ["--no-path-resolution"])["services"]["app"]
    #expect(
      service["label_file"] == ["first.labels", "second.labels", "first.labels", "third.labels"])
    #expect(service["labels"] == ["MODE": "first", "SEEN": "first"])

    try write(
      "services: {app: {label_file: !override [second.labels]}}",
      to: "override.yaml", in: directory)
    let overridden = try render(in: directory, files: layers)["services"]["app"]
    #expect(overridden["labels"] == ["MODE": "second"])

    try write(
      "services: {app: {label_file: !reset []}}", to: "override.yaml", in: directory)
    let reset = try render(in: directory, files: layers)["services"]["app"]
    #expect(reset.object["label_file"] == nil)
    #expect(reset.object["labels"] == nil)
  }

  @Test func includeDevNullDisablesTheIncludedDefaultEnvFile() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write("VALUE=from-dotenv\n", to: "component/.env", in: directory)
    try write("VALUE=from-explicit-file\n", to: "explicit.env", in: directory)
    try write(
      """
      services:
        app:
          image: alpine
          environment: {VALUE: '${VALUE:-fallback}'}
      """, to: "component/compose.yaml", in: directory)

    for (entry, expected) in [
      ("component/compose.yaml", "from-dotenv"),
      ("{path: component/compose.yaml, env_file: /dev/null}", "fallback"),
      ("{path: component/compose.yaml, env_file: [/dev/null, explicit.env]}", "from-explicit-file"),
    ] {
      try write("include: [\(entry)]", to: "compose.yaml", in: directory)
      let model = try render(in: directory)
      #expect(model["services"]["app"]["environment"]["VALUE"] == .string(expected))
    }

    try write(
      "include: [{path: component/compose.yaml, env_file: [/dev/null, missing.env]}]",
      to: "compose.yaml", in: directory)
    let rejected = try config(in: directory)
    #expect(rejected.status == 1)
    #expect(rejected.error.contains("missing.env"))
  }

  @Test(arguments: ["include", "extends", "same-directory"])
  func rebasesWatchSymlinksBeforeMergingLayers(_ source: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let physicalPath = try #require(realpath(directory.path, nil))
    defer { free(physicalPath) }
    let subdirectory = source == "same-directory" ? "" : "component/"
    let template = subdirectory + "template.yaml"
    let declaration =
      source == "include"
      ? "include: [\(template)]"
      : "services: {app: {extends: {file: \(template), service: app}}}"
    try write(declaration, to: "compose.yaml", in: directory)
    try write(
      """
      services:
        app:
          image: alpine
          profiles: [dev]
          develop:
            watch: [{path: ./watch/uncreated, action: rebuild}]
      """, to: template, in: directory)
    try write(
      "services: {app: {develop: {watch: [{path: actual/uncreated, action: rebuild}]}}}",
      to: "overlay.yaml", in: directory)
    try write("", to: "actual/placeholder", in: directory)
    let link = directory.appendingPathComponent(subdirectory + "watch")
    try FileManager.default.createSymbolicLink(
      atPath: link.path, withDestinationPath: subdirectory.isEmpty ? "actual" : "../actual")

    for flags in [[], ["--no-path-resolution"]] {
      let result = try render(
        in: directory, files: ["compose.yaml", "overlay.yaml"], flags: flags + ["app"])
      let paths = result["services"]["app"]["develop"]["watch"].array.map { $0["path"] }
      let expected =
        flags.isEmpty ? String(cString: physicalPath) + "/actual/uncreated" : "actual/uncreated"
      #expect(paths == [.string(expected)])
    }

    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(
      atPath: link.path, withDestinationPath: "missing")
    let rejected = try config(in: directory, flags: ["--no-path-resolution", "app"])
    #expect(rejected.status == 1)
  }

  @Test func rebasesSameDirectoryExtendsFilePaths() throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try write(
      "services: {app: {extends: {file: template.yaml, service: app}}}",
      to: "compose.yaml", in: directory)
    try write(
      "services: {app: {image: alpine, build: ./build, env_file: ./local.env, volumes: ['./source:/source']}}",
      to: "template.yaml", in: directory)
    try write("ORIGIN=test", to: "local.env", in: directory)

    let result = try render(in: directory, flags: ["--no-path-resolution", "--no-env-resolution"])
    let service = result["services"]["app"]
    #expect(service["build"]["context"] == "build")
    #expect(service["env_file"].array.first?["path"] == "local.env")
    #expect(service["volumes"].array.first?["source"] == "source")
  }

  @Test(arguments: ["include", "extends"])
  func preservesWindowsPathsInReferences(_ source: String) throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let declaration =
      source == "include"
      ? "include: [component/template.yaml]"
      : "services: {app: {extends: {file: component/template.yaml, service: app}}}"
    try write(declaration, to: "compose.yaml", in: directory)
    let workload = """
      services:
        app:
          image: alpine
          build: {ssh: ['id=C:/ssh/key']}
      """
    let resources = """
          volumes: [mounted:/data]
          configs: [settings]
          secrets: [token]
      volumes:
        mounted: {driver: local, driver_opts: {type: none, o: bind, device: 'C:/host/data'}}
      configs:
        settings: {file: 'C:/host/settings.cfg'}
      secrets:
        token: {file: 'C:/host/token'}
      """
    try write(
      source == "include" ? workload + "\n" + resources : workload,
      to: "component/template.yaml", in: directory)

    let result = try render(in: directory)
    #expect(result["services"]["app"]["build"]["ssh"] == ["id=C:/ssh/key"])
    if source == "include" {
      #expect(result["volumes"]["mounted"]["driver_opts"]["device"] == "C:/host/data")
      #expect(result["configs"]["settings"]["file"] == "C:/host/settings.cfg")
      #expect(result["secrets"]["token"]["file"] == "C:/host/token")
    }
  }

  private func write(_ contents: String, to path: String, in directory: URL) throws {
    let file = directory.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: file, atomically: true, encoding: .utf8)
  }

  private func render(
    in directory: URL, files: [String] = ["compose.yaml"], format: String = "json",
    flags: [String] = []
  ) throws -> Value {
    let result = try config(in: directory, files: files, format: format, flags: flags)
    try #require(result.status == 0, "\(result.error)")
    let output = try String(
      contentsOf: directory.appendingPathComponent("rendered"), encoding: .utf8)
    if format == "yaml" { return try #require(ComposeYAML.parse(output).first) }
    return try Value.parseJSON(output)
  }

  private func config(
    in directory: URL, files: [String] = ["compose.yaml"], format: String = "json",
    flags: [String] = []
  ) throws -> (status: Int32, error: String) {
    let process = Process()
    process.executableURL = try composeExecutable()
    process.currentDirectoryURL = directory
    process.environment = [
      "PATH": "/usr/bin:/bin",
      "HOME": directory.path,
      "COMPOSE_DISABLE_ENV_FILE": "true",
    ]
    process.arguments =
      ["-p", "cc19-config"] + files.flatMap { ["-f", directory.appendingPathComponent($0).path] }
      + ["config", "-o", "rendered", "--format", format] + flags
    let errors = Pipe()
    process.standardError = errors
    try process.run()
    let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, error)
  }
}
