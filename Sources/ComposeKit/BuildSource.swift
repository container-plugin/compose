import ContainerizationArchive
import Foundation

enum BuildSource: Sendable {
  case directory(URL)
  case http(URL)
  case stdin
  case git(
    repository: URL, reference: String, subdirectory: String?, checksum: String?, keepGit: Bool?,
    submodules: Bool)

  struct Prepared {
    let context: URL
    var defaultDockerfile: URL?
  }

  init(_ context: String, project: Project, service: String) throws {
    let invalid = ComposeError(
      "service \(service) has an unsupported build context. Use a local directory, an HTTP(S) archive or Git repository, or select a Buildx builder"
    )
    guard !context.contains("\0"), !context.hasPrefix("service:") else {
      throw invalid
    }
    if context == "-" {
      self = .stdin
      return
    }
    let shorthand = context.hasPrefix("github.com/")
    var remote = shorthand ? "https://" + context : context
    if let scp = remote.wholeMatch(
      of: #/git@(?<host>\[[a-fA-F0-9:]+\]|[a-zA-Z0-9][a-zA-Z0-9.-]*):(?<path>.+)/#)
    {
      let path =
        scp.path.hasPrefix("/")
        ? String(scp.path)
        : scp.path.hasPrefix("~/") ? "/" + scp.path : "/~/" + scp.path
      remote = "ssh://git@" + scp.host + path
    }
    guard remote.contains("://") || remote.hasPrefix("git@") else {
      let directory = URL(
        fileURLWithPath: absolutePath(context, relativeTo: project.directory), isDirectory: true)
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
        isDirectory.boolValue
      else {
        throw ComposeError("service \(service) build context is not a directory: \(directory.path)")
      }
      self = .directory(directory)
      return
    }
    guard var parsed = URLComponents(string: remote), let host = parsed.host, !host.isEmpty,
      let scheme = parsed.scheme?.lowercased(), ["http", "https", "git", "ssh"].contains(scheme),
      parsed.password == nil,
      parsed.user == nil
        || (scheme == "ssh"
          && parsed.user?.wholeMatch(of: #/[a-zA-Z0-9_][a-zA-Z0-9_.-]*/#) != nil),
      !host.hasPrefix("-"), !host.contains(where: { $0.isWhitespace || $0.isNewline })
    else { throw invalid }
    guard scheme == "git" || scheme == "ssh" || shorthand || parsed.path.hasSuffix(".git") else {
      guard let url = parsed.url else { throw invalid }
      self = .http(url)
      return
    }

    let fragment = parsed.fragment?.split(
      separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let query = parsed.queryItems ?? []
    let flags: Set<String> = ["keep-git-dir", "submodules"]
    let fields = flags.union(["branch", "tag", "ref", "subdir", "checksum", "commit"])
    guard
      query.allSatisfy({
        fields.contains($0.name) && ($0.value?.isEmpty == false || flags.contains($0.name))
      }),
      Set(query.map(\.name)).count == query.count
    else { throw ComposeError("service \(service) has unsupported Git context selectors") }
    let selectors = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
    let branch = selectors["branch"].map { $0.hasPrefix("refs/heads/") ? $0 : "refs/heads/" + $0 }
    let tag = selectors["tag"].map { $0.hasPrefix("refs/tags/") ? $0 : "refs/tags/" + $0 }
    let references = Set(
      [branch, tag, selectors["ref"], fragment?.first.map(String.init)]
        .compactMap { $0 }.filter { !$0.isEmpty })
    guard references.count <= 1, selectors["checksum"] == nil || selectors["commit"] == nil else {
      throw ComposeError("service \(service) has conflicting Git context selectors")
    }
    let reference = references.first ?? "HEAD"
    guard !reference.hasPrefix("-"), !reference.hasSuffix("/"), !reference.contains(".."),
      reference.wholeMatch(of: #/[a-zA-Z0-9_./@+\-]+/#) != nil
    else { throw ComposeError("service \(service) has an invalid Git context reference") }
    let fragmentPath = fragment?.dropFirst().first.map(String.init) ?? ""
    let queryPath = selectors["subdir"] ?? ""
    for path in [fragmentPath, queryPath] where !path.isEmpty {
      try Self.checkRelative(path, purpose: "Git context subdirectory")
    }
    let fragmentDirectory = fragmentPath.split(separator: "/").filter { $0 != "." }.joined(
      separator: "/")
    guard fragmentDirectory.isEmpty || queryPath.isEmpty || queryPath == fragmentDirectory else {
      throw ComposeError("service \(service) has conflicting Git context subdirectories")
    }
    let subdirectory = queryPath.isEmpty ? fragmentDirectory : queryPath
    let checksum = selectors["checksum"] ?? selectors["commit"]
    if let checksum, checksum.wholeMatch(of: #/[a-fA-F0-9]{7,64}/#) == nil {
      throw ComposeError("service \(service) has an invalid Git context checksum")
    }
    func flag(_ key: String) throws -> Bool? {
      guard let value = selectors[key] else { return nil }
      if value.isEmpty { return true }
      guard let result = parseComposeBoolean(value) else {
        throw ComposeError("service \(service) has an invalid \(key) selector")
      }
      return result
    }
    let keepGit = try flag("keep-git-dir")
    let submodules = try flag("submodules") ?? true
    parsed.query = nil
    parsed.fragment = nil
    guard let repository = parsed.url else { throw invalid }
    self = .git(
      repository: repository, reference: reference,
      subdirectory: subdirectory.isEmpty ? nil : subdirectory,
      checksum: checksum,
      keepGit: keepGit, submodules: submodules)
  }

  var isStdin: Bool {
    if case .stdin = self { return true }
    return false
  }

  var needsWorkspace: Bool {
    if case .directory = self { return false }
    return true
  }

  var gitRepository: URL? {
    if case .git(let repository, _, _, _, _, _) = self { return repository }
    return nil
  }

  func prepare(
    in workspace: URL, gitAccess: GitBuildAccess = .init(), suppressGitDiagnostics: Bool = false,
    cancellation: WatchCancellation? = nil
  ) throws -> Prepared {
    try cancellation?.check()
    let root = workspace.appendingPathComponent("context", isDirectory: true)
    switch self {
    case .directory(let path):
      return Prepared(context: path)
    case .http(let url):
      let download = workspace.appendingPathComponent("input")
      try Self.download(url, to: download, cancellation: cancellation)
      return try Self.prepareInput(download, in: root, remoteFilename: url.lastPathComponent)
    case .stdin:
      let input = workspace.appendingPathComponent("input")
      try Self.stageStdin(at: input)
      return try Self.prepareInput(input, in: root)
    case .git(
      let repository, let reference, let subdirectory, let checksum, let keepGit, let submodules):
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      let commands = try GitCommands(repository: repository, access: gitAccess)
      func git(
        _ arguments: [String], capture: Bool = false, allowCredentials: Bool = true
      ) throws -> String {
        try commands.run(
          arguments, in: root, capture: capture, allowCredentials: allowCredentials,
          suppressDiagnostics: suppressGitDiagnostics, cancellation: cancellation)
      }
      _ = try git(["init", "--quiet", "--template="])
      _ = try git(["remote", "add", "origin", repository.absoluteString])
      _ = try git(["fetch", "--quiet", "--depth=1", "--", "origin", reference])
      if let checksum {
        let actual = try git(["rev-parse", "FETCH_HEAD^{commit}"], capture: true)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = checksum.lowercased()
        if !actual.lowercased().hasPrefix(expected) {
          let fetched = try git(["rev-parse", "FETCH_HEAD"], capture: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
          guard fetched.lowercased().hasPrefix(expected) else {
            throw ComposeError(
              "Git context checksum mismatch. Expected \(checksum), received \(actual)")
          }
        }
      }
      _ = try git(["checkout", "--quiet", "--detach", "FETCH_HEAD", "--"])
      if submodules,
        FileManager.default.fileExists(atPath: root.appendingPathComponent(".gitmodules").path)
      {
        _ = try git(
          ["submodule", "update", "--init", "--recursive", "--depth=1"], allowCredentials: false)
      }
      let retainGit =
        (keepGit ?? gitAccess.keepGit) && (subdirectory?.isEmpty != false || subdirectory == ".")
      try Self.validateLinks(in: root, removeGitMetadata: !retainGit)
      guard let subdirectory, !subdirectory.isEmpty else { return Prepared(context: root) }
      return Prepared(
        context: try Self.child(subdirectory, of: root, purpose: "Git build context subdirectory"))
    }
  }

  static func stageStdin(at path: URL) throws {
    let manager = FileManager.default
    guard
      manager.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
    else { throw ComposeError("could not stage build stdin") }
    let destination = try FileHandle(forWritingTo: path)
    defer { try? destination.close() }
    while let bytes = try FileHandle.standardInput.read(upToCount: 1024 * 1024), !bytes.isEmpty {
      try destination.write(contentsOf: bytes)
    }
    guard try destination.offset() > 0 else { throw ComposeError("build stdin is empty") }
  }

  private static func prepareInput(_ input: URL, in root: URL, remoteFilename: String? = nil)
    throws -> Prepared
  {
    let manager = FileManager.default
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    guard let filter = try archiveFilter(input) else {
      if let name = remoteFilename, !name.isEmpty, name != ".", name != "..", !name.contains("/") {
        let recipe = root.appendingPathComponent(name)
        try manager.moveItem(at: input, to: recipe)
        return Prepared(context: root, defaultDockerfile: recipe)
      }
      return Prepared(context: root, defaultDockerfile: input)
    }
    let reader = try ArchiveReader(format: .ustar, filter: filter, file: input)
    for (entry, _) in reader.makeStreamingIterator() {
      guard let name = entry.path, !name.hasPrefix("/"),
        !name.split(separator: "/").contains(".."), entry.hardlink == nil
      else { throw ComposeError("unsafe path or hard link in downloaded build context") }
    }
    try reader.throwIfStreamFailed()
    guard
      try ArchiveReader(format: .ustar, filter: filter, file: input)
        .extractContents(to: root).isEmpty
    else {
      throw ComposeError("downloaded build context contains unsafe paths or unsupported entries")
    }
    try validateLinks(in: root)
    return Prepared(context: root)
  }

  private static func archiveFilter(_ path: URL) throws -> Filter? {
    let file = try FileHandle(forReadingFrom: path)
    defer { try? file.close() }
    let header = try file.read(upToCount: 512) ?? Data()
    if header.starts(with: [0x1f, 0x8b, 0x08]) { return .gzip }
    if header.starts(with: [0x42, 0x5a, 0x68]) { return .bzip2 }
    if header.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) { return .xz }
    if header.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) { return .zstd }
    if header.count >= 8, (0x50...0x5f).contains(header[0]),
      header[1..<4].elementsEqual([0x2a, 0x4d, 0x18])
    {
      return .zstd
    }
    guard header.count == 512 else { return nil }
    let stored = String(decoding: header[148..<156].prefix { $0 != 0 }, as: UTF8.self)
      .trimmingCharacters(in: .whitespaces)
    let checksum =
      header[..<148].reduce(0) { $0 + Int($1) } + 8 * 32
      + header[156...].reduce(0) { $0 + Int($1) }
    return Int(stored, radix: 8) == checksum ? Filter.none : nil
  }

  static func download(
    _ url: URL, to file: URL, cancellation: WatchCancellation? = nil
  ) throws {
    _ = try runBuildTool(
      "curl",
      [
        "--disable", "--fail", "--silent", "--show-error", "--location", "--globoff",
        "--proto", "=http,https", "--proto-redir", "=http,https", "--output", file.path,
        "--", url.absoluteString,
      ], cancellation: cancellation)
  }

  static func httpURL(_ text: String) -> URL? {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme), url.host?.isEmpty == false,
      url.user == nil, url.password == nil
    else { return nil }
    return url
  }

  static func checkRelative(_ path: String, purpose: String) throws {
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
      !path.split(separator: "/").contains("..")
    else { throw ComposeError("\(purpose) must be a relative path within the build context") }
  }

  static func child(_ path: String, of root: URL, purpose: String) throws -> URL {
    try checkRelative(path, purpose: purpose)
    let child = root.appendingPathComponent(path).standardizedFileURL
    let resolvedPath = child.resolvingSymlinksInPath().path
    let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
    guard resolvedPath == rootPath || resolvedPath.hasPrefix(rootPath + "/") else {
      throw ComposeError("\(purpose) escapes the build context")
    }
    return child
  }

  private static func validateLinks(in root: URL, removeGitMetadata: Bool = false) throws {
    let manager = FileManager.default
    let entries = manager.enumerator(
      at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [],
      errorHandler: { _, _ in false })
    guard let entries else { throw ComposeError("cannot read downloaded build context") }
    for case let file as URL in entries {
      if removeGitMetadata && file.lastPathComponent.caseInsensitiveCompare(".git") == .orderedSame
      {
        entries.skipDescendants()
        try manager.removeItem(at: file)
        continue
      }
      guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true else {
        continue
      }
      let target = try manager.destinationOfSymbolicLink(atPath: file.path)
      let rootPath = root.standardizedFileURL.path
      let resolved = file.deletingLastPathComponent().appendingPathComponent(target)
        .standardizedFileURL
      let remaining = target.split(separator: "/").drop(while: { $0 == "." || $0 == ".." })
      guard !target.hasPrefix("/"), !remaining.contains(".."),
        resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/")
      else {
        throw ComposeError(
          "downloaded build context contains a symbolic link outside its directory")
      }
    }
  }
}

enum BuildToolOutput {
  case inherit, capture, discard
}

func runBuildTool(
  _ name: String, _ arguments: [String], in workingDirectory: URL? = nil,
  environment: [String: String]? = nil, output: BuildToolOutput = .inherit,
  suppressDiagnostics: Bool = false, cancellation: WatchCancellation? = nil
) throws -> String {
  guard !arguments.contains(where: { $0.contains("\0") }) else {
    throw ComposeError("invalid argument for \(name)")
  }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = [name] + arguments
  process.currentDirectoryURL = workingDirectory
  var childEnvironment = environment ?? ProcessInfo.processInfo.environment
  if let path = childEnvironment["PATH"] {
    childEnvironment["PATH"] = path.split(separator: ":").filter { $0.hasPrefix("/") }.joined(
      separator: ":")
  }
  process.environment = childEnvironment
  process.standardInput = FileHandle.nullDevice
  if suppressDiagnostics { process.standardError = FileHandle.nullDevice }
  if let cancellation {
    if output == .inherit || !suppressDiagnostics { TerminalProgress.relinquishForBuildTool() }
    let stdout: FileHandle? =
      output == .capture
      ? nil
      : (output == .inherit ? .standardOutput : .nullDevice)
    guard
      let result = try SupervisedCommand.capture(
        process, stdout: stdout, stderr: suppressDiagnostics ? .nullDevice : .standardError,
        cancellation: cancellation
      )
    else { throw ComposeError("\(name) exceeded its supervision timeout") }
    guard result.status == 0 else {
      throw ComposeError("\(name) exited with status \(result.status)", code: result.status)
    }
    return String(decoding: result.output, as: UTF8.self)
  }
  let capture = output == .capture ? Pipe() : nil
  if let capture {
    process.standardOutput = capture
  } else if output == .discard {
    process.standardOutput = FileHandle.nullDevice
  }
  if output == .inherit || !suppressDiagnostics { TerminalProgress.relinquishForBuildTool() }
  try process.run()
  let contents = capture?.fileHandleForReading.readDataToEndOfFile() ?? Data()
  process.waitUntilExit()
  let code = AppleCLI().terminationCode(process)
  guard code == 0 else {
    throw ComposeError("\(name) exited with status \(code)", code: code)
  }
  return String(decoding: contents, as: UTF8.self)
}
