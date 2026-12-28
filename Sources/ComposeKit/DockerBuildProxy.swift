import Foundation

enum DockerBuildProxy {
  private static let fields = [
    "httpProxy": "HTTP_PROXY", "httpsProxy": "HTTPS_PROXY", "ftpProxy": "FTP_PROXY",
    "noProxy": "NO_PROXY", "allProxy": "ALL_PROXY",
  ]

  static let variableNames = Set(fields.values.flatMap { [$0, $0.lowercased()] })

  private struct Configuration: Decodable {
    let currentContext: String?
    let proxies: Object?
  }

  private struct Context: Decodable {
    struct Endpoint: Decodable {
      let host: String

      enum CodingKeys: String, CodingKey {
        case host = "Host"
      }
    }

    let endpoints: [String: Endpoint]

    enum CodingKeys: String, CodingKey {
      case endpoints = "Endpoints"
    }
  }

  static func configuredDirectory(in environment: [String: String]) -> String? {
    guard let path = environment["DOCKER_CONFIG"], !path.isEmpty else { return nil }
    if path.hasPrefix("/") { return path }
    return absolutePath(path, relativeTo: .currentDirectory(), home: nil)
  }

  static func arguments() -> [String: String] {
    values(forLaunch: false)
  }

  static func launchEnvironment() -> [String: String] {
    values(forLaunch: true).filter { !$0.value.utf8.contains(0) }
  }

  private static func values(forLaunch: Bool) -> [String: String] {
    let environment = ProcessInfo.processInfo.environment
    let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
    let path =
      configuredDirectory(in: environment)
      ?? absolutePath(home + "/.docker", relativeTo: .currentDirectory(), home: nil)
    let configDirectory = URL(fileURLWithPath: path, isDirectory: true)
    guard
      let data = try? Data(contentsOf: configDirectory.appendingPathComponent("config.json")),
      let config = try? JSONDecoder().decode(Configuration.self, from: data),
      let proxies = config.proxies, !proxies.isEmpty,
      let host = daemonHost(config.currentContext, in: configDirectory, environment: environment)
    else { return [:] }

    // Docker's SSH connection helper substitutes this daemon host for the SSH endpoint.
    let proxyHost = forLaunch && host.hasPrefix("ssh://") ? "http://docker.example.com" : host
    guard let proxy = proxies[proxyHost] ?? proxies["default"] else { return [:] }

    var result: [String: String] = [:]
    for (field, argument) in fields {
      guard case .string(let value) = proxy[field], !value.isEmpty else { continue }
      result[argument] = value
      result[argument.lowercased()] = value
    }
    return result
  }

  private static func daemonHost(
    _ currentContext: String?, in directory: URL, environment: [String: String]
  ) -> String? {
    let socket = "unix:///var/run/docker.sock"
    let tls = ["DOCKER_TLS", "DOCKER_TLS_VERIFY"].contains { environment[$0]?.isEmpty == false }
    if let override = environment["DOCKER_HOST"], !override.isEmpty {
      let host = override.trimmingCharacters(in: .whitespacesAndNewlines)
      if host.isEmpty { return tls ? "tcp://localhost:2376" : socket }
      if host == "unix://" { return socket }
      let url = host.contains("://") ? host : "tcp://" + host
      guard url.hasPrefix("tcp://") else { return url }
      guard var endpoint = URLComponents(string: url) else { return nil }
      if endpoint.host?.isEmpty != false { endpoint.host = "localhost" }
      if endpoint.port == nil { endpoint.port = 2375 }
      return endpoint.string
    }

    let context =
      [environment["DOCKER_CONTEXT"], currentContext].compactMap { $0 }.first {
        !$0.isEmpty
      } ?? "default"
    guard context != "default" else { return tls ? "tcp://localhost:2376" : socket }
    let file = directory.appendingPathComponent("contexts/meta/\(digest(context))/meta.json")
    guard let data = try? Data(contentsOf: file),
      let metadata = try? JSONDecoder().decode(Context.self, from: data)
    else { return nil }
    return metadata.endpoints["docker"]?.host
  }
}
