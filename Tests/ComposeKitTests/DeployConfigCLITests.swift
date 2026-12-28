import Foundation
import Testing

@testable import ComposeKit

struct DeployConfigCLITests {
  @Test func deployReservationsPreserveBaseEntriesAndBindGenericResourceCounts() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let base = directory.appendingPathComponent("compose.yaml")
    let override = directory.appendingPathComponent("override.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    try """
    services:
      app:
        image: alpine
        deploy:
          resources:
            reservations:
              devices:
                - {capabilities: [gpu], device_ids: [a]}
                - {capabilities: [gpu], device_ids: [a]}
              generic_resources:
                - discrete_resource_spec: {kind: GPU, value: '1'}
                - discrete_resource_spec: {kind: GPU, value: '1'}
    """.write(to: base, atomically: true, encoding: .utf8)
    try """
    services:
      app:
        deploy:
          resources:
            reservations:
              devices:
                - {capabilities: [gpu], device_ids: [a]}
                - {capabilities: [gpu], device_ids: [b]}
                - {capabilities: [gpu], device_ids: [b]}
              generic_resources:
                - discrete_resource_spec: {kind: GPU, value: '1'}
                - discrete_resource_spec: {kind: FPGA, value: 2.75}
                - discrete_resource_spec: {kind: FPGA, value: 2.75}
                - discrete_resource_spec: {}
    """.write(to: override, atomically: true, encoding: .utf8)
    let args = [
      "-f", base.path, "-f", override.path, "config", "--format=json", "-o", output.path,
    ]
    for raw in [false, true] {
      try #require(await Compose.run(args + (raw ? ["--no-interpolate"] : [])) == 0)
      let model = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))
      let reservations = model["services"]["app"]["deploy"]["resources"]["reservations"]
      #expect(
        reservations["devices"].array.map { $0["device_ids"].strings } == [["a"], ["a"], ["b"]])
      let resources = reservations["generic_resources"].array.map { $0["discrete_resource_spec"] }
      let gpuCount: Value = raw ? "1" : 1
      let fpgaCount: Value = raw ? .double(2.75) : 2
      let unspecified: Value = raw ? [:] : ["kind": "", "value": 0]
      #expect(
        resources == [
          ["kind": "GPU", "value": gpuCount], ["kind": "GPU", "value": gpuCount],
          ["kind": "FPGA", "value": fpgaCount], unspecified,
        ])
    }
  }

  @Test func malformedGenericResourceCountFailsTypedConfig() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    try """
    services:
      app:
        image: alpine
        deploy:
          resources:
            reservations:
              generic_resources:
                - discrete_resource_spec: {kind: GPU, value: two}
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-f", input.path, "config", "-q"]
    #expect(await Compose.run(args) == 1)
    #expect(await Compose.run(args + ["--no-interpolate"]) == 0)
  }

  @Test func castsDeploymentFieldsBeforeMergingLayers() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let base = directory.appendingPathComponent("compose.yaml")
    let override = directory.appendingPathComponent("override.yaml")
    try """
    services:
      app.with-dot:
        image: alpine
        scale: invalid
        deploy: {replicas: invalid}
    """.write(to: base, atomically: true, encoding: .utf8)
    try """
    services:
      app.with-dot:
        scale: 2
        deploy: {replicas: 2}
    """.write(to: override, atomically: true, encoding: .utf8)
    let args = ["-f", base.path, "-f", override.path, "config", "-q"]
    #expect(await Compose.run(args) == 1)
    #expect(await Compose.run(args + ["--no-interpolate"]) == 0)
  }

  @Test func checksNegativeReplicaCountsOnlyForActiveServicesWithConsistencyEnabled() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    try """
    services:
      app: {image: alpine}
      worker:
        image: alpine
        profiles: [workers]
        scale: -1
        deploy: {replicas: -1}
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-f", input.path, "config", "--format=json", "-o", output.path]
    #expect(await Compose.run(args) == 0)
    let active = ["--profile", "workers"] + args
    #expect(await Compose.run(active) == 1)
    try #require(await Compose.run(active + ["--no-consistency"]) == 0)
    let worker = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))["services"][
      "worker"]
    #expect(worker["scale"] == -1)
    #expect(worker["deploy"]["replicas"] == -1)
  }

  @Test func deployPoliciesRenderTypedFieldsAndRetainUnresolvedRestartAttempts() async throws {
    let directory = try envFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("compose.yaml")
    let output = directory.appendingPathComponent("rendered.json")
    try """
    services:
      app:
        image: alpine
        restart: always
        deploy:
          restart_policy: {condition: on-failure, max_attempts: '${COMPOSE_PROJECT_NAME}'}
          update_config: {failure_action: '', max_failure_ratio: 0.123456789012345, parallelism: 0}
          rollback_config: {failure_action: '', max_failure_ratio: '0.999999999'}
      empty:
        image: alpine
        deploy: {restart_policy: {condition: '', delay: 0s}}
      retained:
        image: alpine
        restart: 'always:002'
        deploy: {restart_policy: {delay: 0s}}
    """.write(to: input, atomically: true, encoding: .utf8)
    let args = ["-p", "3", "-f", input.path, "config", "--format=json", "-o", output.path]
    try #require(await Compose.run(args) == 0)
    let services = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))["services"]
    let deploy = services["app"]["deploy"]
    #expect(
      deploy["update_config"] == ["max_failure_ratio": .double(0.12345679), "parallelism": 0])
    #expect(deploy["rollback_config"] == ["max_failure_ratio": 1])
    #expect(services["empty"]["deploy"]["restart_policy"] == ["delay": "0s"])
    #expect(services["retained"]["restart"] == "always:2")
    #expect(services["app"]["restart"] == "on-failure:3")
    try #require(await Compose.run(args + ["--no-interpolate"]) == 0)
    let raw = try Value.parseJSON(String(contentsOf: output, encoding: .utf8))["services"]["app"]
    #expect(raw["restart"] == "always")
    #expect(raw["deploy"]["restart_policy"]["max_attempts"] == "${COMPOSE_PROJECT_NAME}")
  }
}
