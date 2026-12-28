import Foundation

struct DockerPlugins {
  let environment: [String: String]

  var directories: [String] {
    struct Configuration: Decodable {
      let cliPluginsExtraDirs: [String]?
    }
    let config =
      environment["DOCKER_CONFIG"].flatMap { Self.absolute($0) ? $0 : nil }
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".docker").path
    let extra = (try? Data(contentsOf: URL(fileURLWithPath: config + "/config.json"))).flatMap {
      try? JSONDecoder().decode(Configuration.self, from: $0).cliPluginsExtraDirs
    }
    return (extra ?? []).filter(Self.absolute) + [
      config + "/cli-plugins",
      "/Applications/Docker.app/Contents/Resources/cli-plugins",
      "/opt/homebrew/lib/docker/cli-plugins",
      "/usr/local/lib/docker/cli-plugins",
      "/usr/local/libexec/docker/cli-plugins",
      "/usr/lib/docker/cli-plugins",
      "/usr/libexec/docker/cli-plugins",
    ]
  }

  var standaloneEnvironment: [String: String] {
    var environment = environment
    environment["DOCKER_CLI_PLUGIN_ORIGINAL_CLI_COMMAND"] = nil
    return environment
  }

  static func absolute(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.utf8.contains(0)
  }
}
