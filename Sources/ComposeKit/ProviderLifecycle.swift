extension Project {
  func hasProvider(_ service: String) -> Bool {
    !(services[service] ?? disabledServices[service] ?? .null)["provider"].isNull
  }

  func provider(_ service: String) throws -> ProviderService? {
    try ProviderService(service, config: services[service]?["provider"] ?? .null)
  }
}

struct ProvisionedProvider {
  let position: Int
  let result: ProviderResult
}

struct ProviderEnvironment {
  static let label = "com.docker.compose.provider-environment"

  var values: [String: String] = [:]
  var observed = false

  var fingerprint: String? {
    guard !values.isEmpty else { return nil }
    return digest(
      values.keys.sorted().map { "\($0)=\(values[$0] ?? "")" }.joined(separator: "\0"))
  }
}

extension Engine {
  var providerClient: ProviderClient {
    ProviderClient(project: project, cli: cli, verbose: options.has("verbose"))
  }

  func providerEnvironment(
    for name: String, results: [String: ProvisionedProvider]
  ) throws -> ProviderEnvironment {
    let service = project.model["services"][name]
    let dependencies = service["depends_on"].object
    var effective = service["environment"].object
    for (key, value) in try project.modelEnvironment(for: service) {
      effective[key] = .string(value)
    }
    var environment = ProviderEnvironment()
    environment.observed = dependencies.allSatisfy { dependency, rule in
      !project.hasProvider(dependency) || results[dependency] != nil
        || (rule["required"].bool == false && project.disabledServices[dependency] != nil)
    }
    let provisioned = dependencies.keys.compactMap { dependency in
      results[dependency].map { (name: dependency, output: $0) }
    }.sorted { $0.output.position < $1.output.position }
    for (dependency, output) in provisioned {
      let result = output.result
      let prefix = dependency.uppercased() + "_"
      for (key, value) in result.prefixed {
        environment.values[prefix + key] = value
        effective[prefix + key] = .string(value)
      }
      for (key, value) in result.raw {
        if let prior = effective[key], prior.string != value {
          let message =
            "provider \(dependency) overrides environment variable \(key) in service \(name)"
          cli.progressWarning(message, resource: .service(name), text: message)
        }
        environment.values[key] = value
        effective[key] = .string(value)
      }
    }
    return environment
  }
}
