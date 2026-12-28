import Foundation

func confirmRemoteProject(_ source: String, options: Options) throws {
  let commands = [
    "up", "create", "run", "build", "watch", "bridge convert", "publish", "scale", "pull", "push",
    "start", "restart", "stop", "down", "rm", "exec", "cp", "kill", "pause", "unpause", "commit",
  ]
  guard commands.contains(options.command), !options.has("dry-run"), !options.has("yes") else {
    return
  }
  warn(
    "A remote Compose project can execute code and access files on this Mac. Trust \(source)? [y/N]"
  )
  guard let answer = readLine()?.lowercased(), ["y", "yes"].contains(answer) else {
    throw ComposeError("operation cancelled by user", code: 130)
  }
}

struct GitProject {
  private struct Reference: Hashable {
    let repository: URL
    let ref: String
  }

  private struct Source {
    let reference: Reference
    let path: String
    let checksum: String?
  }

  private struct Checkout {
    let root: URL
    let commit: String
  }

  private static var scpStyle: Regex<(Substring, user: Substring, host: Substring, path: Substring)>
  {
    #/(?<user>[a-zA-Z0-9_-]+)@(?<host>[a-zA-Z0-9.-]+):(?<path>.+)/#
  }
  private let options: Options
  private let environment: [String: String]
  private var checkouts: [Reference: Checkout] = [:]
  private var trusted = Set<URL>()
  private(set) var origins: [String: String] = [:]

  init(options: Options, environment: [String: String]) {
    self.options = options
    self.environment = environment
  }

  static func accepts(_ path: String) -> Bool {
    if path.hasPrefix("github.com/") || path.wholeMatch(of: scpStyle) != nil { return true }
    guard path.contains("://"), let url = URLComponents(string: path),
      let scheme = url.scheme?.lowercased()
    else {
      return false
    }
    return scheme == "git" || scheme == "ssh"
      || (["http", "https"].contains(scheme) && url.path.hasSuffix(".git"))
  }

  mutating func load(_ value: String) throws -> (file: String, root: URL) {
    let flag = "COMPOSE_EXPERIMENTAL_GIT_REMOTE"
    if let setting = environment[flag], !setting.isEmpty {
      guard let enabled = parseComposeBoolean(setting) else {
        throw ComposeError("\(flag) environment variable expects a boolean value")
      }
      guard enabled else { throw ComposeError("git remote resource is disabled by \(flag)") }
    }
    let source = try Self.parse(value)
    let repository = source.reference.repository
    if !trusted.contains(repository) {
      try confirmRemoteProject(repository.absoluteString, options: options)
      trusted.insert(repository)
    }
    let checkout: Checkout
    if let existing = checkouts[source.reference] {
      try Self.verify(source.checksum, against: existing.commit)
      checkout = existing
    } else {
      checkout = try prepare(source)
      checkouts[source.reference] = checkout
    }
    let file = try Self.file(source.path, in: checkout.root).path
    origins[file] = value
    return (file, checkout.root)
  }

  func root(containing file: String) -> URL? {
    checkouts.values.lazy.map(\.root).first { file.hasPrefix($0.path + "/") || file == $0.path }
  }

  static func localPath(
    _ path: String, relativeTo directory: URL, in root: URL?, expandHome: Bool = true
  ) throws -> String {
    guard !path.contains("\0") else { throw ComposeError("invalid Compose file path") }
    let home = expandHome ? ProcessInfo.processInfo.environment["HOME"] : nil
    let absolute = absolutePath(path, relativeTo: directory, home: home)
    guard let root else { return absolute }
    let prefix = root.path + "/"
    guard absolute == root.path || absolute.hasPrefix(prefix) else {
      throw ComposeError("Compose file reference escapes the Git repository")
    }
    let relative = absolute == root.path ? "." : String(absolute.dropFirst(prefix.count))
    return try BuildSource.child(relative, of: root, purpose: "Compose Git path").path
  }

  private func prepare(_ source: Source) throws -> Checkout {
    let reference = source.reference
    let repository = reference.repository
    let access = GitBuildAccess(
      sshAgent: repository.scheme == "ssh"
        ? ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? "" : nil)
    let (object, commit) = try Self.resolve(reference, access: access)
    try Self.verify(source.checksum, against: commit)

    let manager = FileManager.default
    let cache =
      ProcessInfo.processInfo.environment["XDG_CACHE_HOME"]
      .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
      ?? manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
    let cacheDirectory = cache.appendingPathComponent("container-compose/git", isDirectory: true)
      .resolvingSymlinksInPath()
    let cached = cacheDirectory.appendingPathComponent(commit, isDirectory: true)
    if try Self.cachedDirectory(cached) { return Checkout(root: cached, commit: commit) }
    let directory = options.dryRunSourceDirectory?.appendingPathComponent("git") ?? cacheDirectory
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let destination = directory.appendingPathComponent(commit, isDirectory: true)
    let checkout = Checkout(root: destination, commit: commit)
    if try Self.cachedDirectory(destination) { return checkout }
    let stage = directory.appendingPathComponent(
      ".checkout-" + UUID().uuidString, isDirectory: true)
    try manager.createDirectory(
      at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: stage) }
    let input = BuildSource.git(
      repository: repository, reference: object, subdirectory: nil, checksum: commit,
      keepGit: false,
      submodules: false)
    let prepared: BuildSource.Prepared
    do {
      prepared = try input.prepare(in: stage, gitAccess: access, suppressGitDiagnostics: true)
    } catch let error as ComposeError where error.description.hasPrefix("git exited with status") {
      throw ComposeError("failed to check out the requested Git Compose commit")
    }
    _ = try Self.file(source.path, in: prepared.context)
    do {
      try manager.moveItem(at: prepared.context, to: destination)
    } catch {
      guard try Self.cachedDirectory(destination) else { throw error }
    }
    return checkout
  }

  private static func resolve(_ reference: Reference, access: GitBuildAccess) throws -> (
    object: String, commit: String
  ) {
    let requested = reference.ref
    if isCommit(requested) { return (requested, requested) }
    let git = try GitCommands(repository: reference.repository, access: access)
    let output: String
    do {
      output = try git.run(
        [
          "ls-remote", "--exit-code", "--", reference.repository.absoluteString, requested,
          requested + "^{}",
        ],
        capture: true, suppressDiagnostics: true)
    } catch let error as ComposeError where error.code == 2 {
      throw ComposeError("Git repository does not contain the requested ref")
    } catch {
      throw ComposeError("failed to access Git Compose repository")
    }
    var objects: [String: String] = [:]
    var first: String?
    for line in output.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t", maxSplits: 1)
      guard fields.count == 2, isCommit(String(fields[0])) else {
        throw ComposeError("unexpected Git ref resolution output")
      }
      let name = String(fields[1])
      objects[name] = String(fields[0])
      if first == nil && !name.hasSuffix("^{}") { first = name }
    }
    guard let name = first, let object = objects[name] else {
      throw ComposeError("unexpected Git ref resolution output")
    }
    return (object, objects[name + "^{}"] ?? object)
  }

  private static func verify(_ checksum: String?, against commit: String) throws {
    if let checksum, !commit.hasPrefix(checksum) {
      throw ComposeError("Git Compose checksum mismatch")
    }
  }

  private static func cachedDirectory(_ destination: URL) throws -> Bool {
    let manager = FileManager.default
    if (try? manager.destinationOfSymbolicLink(atPath: destination.path)) != nil {
      throw ComposeError("invalid Git Compose cache entry")
    }
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: destination.path, isDirectory: &isDirectory) else {
      return false
    }
    guard isDirectory.boolValue else { throw ComposeError("invalid Git Compose cache entry") }
    return true
  }

  private static func file(_ path: String, in root: URL) throws -> URL {
    let target = try BuildSource.child(path, of: root, purpose: "Compose Git path")
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory) {
      let candidates =
        isDirectory.boolValue
        ? ["compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml"].map {
          target.appendingPathComponent($0)
        } : [target]
      for file in candidates {
        let local = try Self.localPath(file.path, relativeTo: root, in: root)
        let resolved = URL(fileURLWithPath: local).resolvingSymlinksInPath()
        if (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
          return file
        }
      }
    }
    throw ComposeError("Git repository does not contain the requested Compose file")
  }

  private static func parse(_ value: String) throws -> Source {
    let invalid = ComposeError("invalid Git Compose reference")
    guard !value.utf8.contains(0), !value.contains(where: \.isNewline) else { throw invalid }
    var address = value.hasPrefix("github.com/") ? "https://" + value : value
    if let scp = address.wholeMatch(of: scpStyle) {
      let path =
        scp.path.hasPrefix("/")
        ? String(scp.path)
        : scp.path.hasPrefix("~/") ? "/" + scp.path : "/~/" + scp.path
      address = "ssh://\(scp.user)@\(scp.host)\(path)"
    }
    guard var url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
      ["http", "https", "git", "ssh"].contains(scheme), let host = url.host, !host.isEmpty,
      !host.hasPrefix("-"), !host.contains(where: \.isWhitespace), !url.path.isEmpty,
      url.password == nil,
      url.user == nil
        || (scheme == "ssh"
          && url.user?.wholeMatch(
            of: #/(?<user>[a-zA-Z0-9_][a-zA-Z0-9_.-]*)/#) != nil)
    else { throw invalid }
    let fragment = (url.fragment ?? "").split(
      separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    var reference = fragment.first.map(String.init) ?? ""
    var path = fragment.dropFirst().first.map(String.init) ?? ""
    var keys = Set<String>()
    var namedRefs = Set<String>()
    var checksum: String?
    for entry in url.queryItems ?? [] {
      guard keys.insert(entry.name).inserted else { throw invalid }
      let option = entry.value ?? ""
      switch entry.name {
      case "branch", "tag":
        let prefix = entry.name == "branch" ? "refs/heads/" : "refs/tags/"
        guard !option.isEmpty else { throw invalid }
        namedRefs.insert(option.hasPrefix(prefix) ? option : prefix + option)
      case "ref":
        guard !option.isEmpty, reference.isEmpty || reference == option else { throw invalid }
        reference = option
      case "subdir":
        guard !option.isEmpty, path.isEmpty || path == option else { throw invalid }
        path = option
      case "checksum", "commit":
        guard checksum == nil, option.wholeMatch(of: #/(?<checksum>[a-fA-F0-9]{7,40})/#) != nil
        else { throw invalid }
        checksum = option.lowercased()
      case "keep-git-dir", "submodules", "fetch-by-commit":
        guard option.isEmpty || parseComposeBoolean(option) != nil else { throw invalid }
      case "mtime":
        guard ["checkout", "commit"].contains(option) else { throw invalid }
      default: throw invalid
      }
    }
    if let named = namedRefs.first {
      guard namedRefs.count == 1, reference.isEmpty || reference == named else { throw invalid }
      reference = named
    }
    if reference.isEmpty { reference = "HEAD" }
    guard !reference.hasPrefix("-"), !reference.hasSuffix("/"), !reference.contains(".."),
      reference.wholeMatch(of: #/(?<ref>[a-zA-Z0-9_./@+\-]+)/#) != nil
    else { throw invalid }
    guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"), !path.utf8.contains(0),
      !path.contains(where: \.isNewline)
    else {
      throw ComposeError("Compose Git path must be a relative path within the Git repository")
    }
    var components: [Substring] = []
    for component in path.split(separator: "/") {
      switch component {
      case ".": continue
      case "..":
        guard components.popLast() != nil else {
          throw ComposeError("Compose Git path must be a relative path within the Git repository")
        }
      default: components.append(component)
      }
    }
    path = components.isEmpty ? "." : components.joined(separator: "/")
    url.scheme = scheme
    url.fragment = nil
    url.query = nil
    guard let repository = url.url else { throw invalid }
    if isCommit(reference.lowercased()) { reference = reference.lowercased() }
    return Source(
      reference: Reference(repository: repository, ref: reference), path: path, checksum: checksum)
  }

  private static func isCommit(_ value: String) -> Bool {
    value.wholeMatch(of: #/(?<commit>[a-f0-9]{40})/#) != nil
  }
}
