import Foundation

struct GitBuildAccess: Sendable {
  var keepGit = false
  var sshAgent: String?
  enum Secret: Sendable {
    case file(URL)
    case bytes(Data)

    func read() throws -> Data {
      switch self {
      case .file(let url): try Data(contentsOf: url)
      case .bytes(let data): data
      }
    }
  }

  var authentication: (id: String, source: Secret)?

  static func secretIDs(for repository: URL) -> [String] {
    guard let host = repository.host else { return [] }
    let port = repository.port.map { ":\($0)" } ?? ""
    return [
      "GIT_AUTH_HEADER.\(host)\(port)", "GIT_AUTH_TOKEN.\(host)\(port)",
      "GIT_AUTH_HEADER", "GIT_AUTH_TOKEN",
    ]
  }

  private static func authorization(id: String, data: Data) throws -> String {
    if id.hasPrefix("GIT_AUTH_TOKEN") {
      guard !data.isEmpty else { throw ComposeError("build Git authentication token is empty") }
      return "Basic " + (Data("x-access-token:".utf8) + data).base64EncodedString()
    }
    guard !data.isEmpty, data.allSatisfy({ (32...126).contains($0) }) else {
      throw ComposeError("build Git authorization header must contain printable ASCII")
    }
    return String(decoding: data, as: UTF8.self)
  }

  func validate(for repository: URL) throws {
    let scheme = repository.scheme?.lowercased()
    if scheme == "ssh", sshAgent?.isEmpty != false {
      throw ComposeError("SSH build context requires build.ssh: [default] or --ssh default")
    }
    if authentication != nil, scheme != "https" {
      throw ComposeError("build Git authentication requires an HTTPS repository")
    }
  }

  func environment(for repository: URL) throws -> [String: String] {
    if repository.scheme?.lowercased() == "ssh", let sshAgent {
      return [
        "GIT_ALLOW_PROTOCOL": "http:https:git:ssh",
        "GIT_SSH_COMMAND":
          "/usr/bin/ssh -F /dev/null -oBatchMode=yes -oStrictHostKeyChecking=yes -oIdentityFile=none -oClearAllForwardings=yes",
        "GIT_SSH_VARIANT": "ssh",
        "SSH_AUTH_SOCK": sshAgent,
      ]
    }
    guard let authentication else { return [:] }
    let authorization = try Self.authorization(
      id: authentication.id, data: authentication.source.read())
    return [
      "GIT_CONFIG_COUNT": "2",
      "GIT_CONFIG_KEY_0": "http.\(repository.absoluteString).extraHeader",
      "GIT_CONFIG_VALUE_0": "Authorization: \(authorization)",
      "GIT_CONFIG_KEY_1": "http.followRedirects",
      "GIT_CONFIG_VALUE_1": "false",
    ]
  }
}

struct GitCommands {
  private let authorization: [String: String]

  init(repository: URL, access: GitBuildAccess) throws {
    authorization = try access.environment(for: repository)
  }

  func run(
    _ arguments: [String], in directory: URL? = nil, capture: Bool = false,
    allowCredentials: Bool = true, suppressDiagnostics: Bool = false,
    cancellation: WatchCancellation? = nil
  ) throws -> String {
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_ASKPASS"] = ""
    environment["GIT_ALLOW_PROTOCOL"] = "http:https:git"
    environment.removeValue(forKey: "SSH_AUTH_SOCK")
    if allowCredentials {
      environment.merge(authorization) { _, configured in configured }
    }
    let location = directory.map { ["-C", $0.path] } ?? ["--git-dir=/dev/null"]
    return try runBuildTool(
      "git",
      location + ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] + arguments,
      environment: environment, output: capture ? .capture : .inherit,
      suppressDiagnostics: suppressDiagnostics
        || (allowCredentials && authorization["GIT_CONFIG_COUNT"] != nil),
      cancellation: cancellation)
  }
}
