import Testing

@testable import ComposeKit

struct ComposeMergeTests {
  @Test func mergesMultiDocumentServicesAndReplacesShellCommands() throws {
    let service = try mergedService(
      """
      services:
        web:
          image: busybox
          command: [echo, base]
          entrypoint: [sh]
          healthcheck: {test: [CMD, base], retries: 4}
          cap_add: [CHOWN]
      ---
      services:
        web:
          command: [echo, echo]
          entrypoint: null
          healthcheck: {test: [CMD, overlay], interval: 5s}
          cap_add: [CHOWN, SETUID]
      """)
    #expect(service["image"] == "busybox")
    #expect(service["command"] == ["echo", "echo"])
    #expect(service.object["entrypoint"] == .some(.null))
    #expect(
      service["healthcheck"] == ["test": ["CMD", "overlay"], "interval": "5s", "retries": 4])
    #expect(service["cap_add"] == ["CHOWN", "SETUID"])
  }

  @Test func mergesEnvironmentAndLabelsByKeyAcrossForms() throws {
    let service = try mergedService(
      """
      services:
        web:
          environment: [MODE=release, BARE, EMPTY=, REMOVE=yes, RESTORE=old]
          labels: {io.example: base, io.keep: kept}
        other: {image: alpine}
      ---
      services:
        web:
          environment: {MODE: debug, REMOVE: !reset ignored, COUNT: 2, RESTORE: null}
          labels: [io.example=debug, io.empty=, io.example=release]
      """)
    #expect(
      service["environment"] == [
        "MODE": "debug", "BARE": .null, "EMPTY": "", "COUNT": 2, "RESTORE": .null,
      ])
    #expect(service["labels"] == ["io.example": "release", "io.keep": "kept", "io.empty": ""])
  }

  @Test func replacesMountsAndPortsWithMatchingIdentitiesInPlace() throws {
    let service = try mergedService(
      """
      services:
        web:
          volumes:
            - {type: volume, source: old, target: /work, read_only: true}
            - other:/other
            - 'C:\\src:D:\\target:ro'
          secrets: [token]
          configs: [settings]
          ports:
            - '127.0.0.1:8080:80/tcp'
            - {host_ip: '::1', target: 60, published: 6060, protocol: udp, name: old}
            - '5000:50'
      ---
      services:
        web:
          volumes:
            - new:/work
            - {type: bind, source: './next', target: 'D:\\target'}
            - last:/last
          secrets: [{source: new-token, target: /run/secrets/token}]
          configs: [{source: new-settings, target: /settings}]
          ports:
            - {host_ip: 127.0.0.1, target: 80, published: '8080', name: new}
            - {host_ip: '::1', target: 60, published: 6060, protocol: udp}
            - '8080:80'
            - '6060:60'
      """)
    #expect(service["volumes"].array.count == 4)
    #expect(service["volumes"].array.first == "new:/work")
    #expect(service["volumes"].array.dropFirst(2).first?["source"] == "./next")
    #expect(service["volumes"].array.last == "last:/last")
    #expect(service["secrets"] == [["source": "new-token", "target": "/run/secrets/token"]])
    #expect(service["configs"] == [["source": "new-settings", "target": "/settings"]])
    #expect(service["ports"].array.count == 5)
    #expect(service["ports"].array.first?["name"] == "new")
    #expect(
      service["ports"].array.dropFirst().first
        == ["host_ip": "::1", "target": 60, "published": 6060, "protocol": "udp"])
    #expect(service["ports"].array.dropFirst(2) == ["5000:50", "8080:80", "6060:60"])
  }

  @Test func appliesOverridesAndNestedResets() throws {
    let service = try mergedService(
      """
      services:
        web:
          image: busybox
          environment: {A: a, B: b}
          ports: ['8080:80']
          volumes: [old:/work, other:/other]
          networks: [one, two]
      ---
      services:
        web:
          image: !reset null
          environment: !override {B: !reset null, C: c}
          ports: !override ['8443:443']
          volumes: !reset []
          networks: !override [three]
          labels: {unused: !reset null, enabled: !override 'true'}
      """)
    #expect(service.object["image"] == nil)
    #expect(service.object["volumes"] == nil)
    #expect(service["environment"] == ["C": "c"])
    #expect(service["ports"] == ["8443:443"])
    #expect(service["networks"] == ["three"])
    #expect(service["labels"] == ["enabled": "true"])
  }

  @Test func mergesDependencyNetworkBuildAndLoggingFormsForExtends() throws {
    let docs = try ComposeYAML.parse(
      """
      build: ./base
      depends_on: [cache]
      networks: {bridge: {aliases: [first]}}
      logging: {driver: local, options: {max-size: 1m}}
      env_file: first.env
      ---
      build: {dockerfile: ./Newfile, args: [MODE=dev]}
      depends_on: {db: {condition: service_healthy}}
      networks: [bridge, another]
      logging: {driver: json-file, options: {max-file: "2"}}
      env_file: [{path: first.env, required: false}, second.env]
      """)
    let base = try #require(docs.first)
    let overlay = try #require(docs.last)
    let result = try ComposeMerge.merge(base, overlay, path: ["services", "site.dev"])
    #expect(
      result["build"] == ["context": "./base", "dockerfile": "./Newfile", "args": ["MODE": "dev"]])
    #expect(result["depends_on"]["cache"] == ["condition": "service_started", "required": true])
    #expect(result["depends_on"]["db"] == ["condition": "service_healthy"])
    #expect(result["networks"] == ["bridge": ["aliases": ["first"]], "another": .null])
    #expect(result["logging"] == ["driver": "json-file", "options": ["max-file": "2"]])
    #expect(result["env_file"] == [["path": "first.env", "required": false], "second.env"])
  }

  @Test func mergesIpamBySubnet() throws {
    let docs = try ComposeYAML.parse(
      """
      networks:
        office:
          ipam:
            config:
              - {subnet: 10.0.0.0/24, gateway: 10.0.0.1}
              - {subnet: 10.1.0.0/24}
      ---
      networks:
        office:
          ipam:
            config:
              - {subnet: 10.0.0.0/24, ip_range: 10.0.0.128/25}
              - {subnet: 10.2.0.0/24}
      """)
    let base = try #require(docs.first)
    let overlay = try #require(docs.last)
    let network = try ComposeMerge.merge(base, overlay)["networks"]["office"]
    #expect(
      network["ipam"]["config"] == [
        ["subnet": "10.0.0.0/24", "gateway": "10.0.0.1", "ip_range": "10.0.0.128/25"],
        ["subnet": "10.1.0.0/24"],
        ["subnet": "10.2.0.0/24"],
      ])
  }

  private func mergedService(_ text: String) throws -> Value {
    let docs = try ComposeYAML.parse(text)
    var result: Value = .object([:])
    for document in docs {
      result = try ComposeMerge.merge(result, document)
    }
    return result["services"]["web"]
  }
}
