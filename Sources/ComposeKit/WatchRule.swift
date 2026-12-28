import Darwin
import Foundation

struct WatchRule {
  enum Action {
    case rebuild
    case restart
    case sync(target: String, followUp: FollowUp?, initial: Bool)
  }

  enum FollowUp {
    case restart
    case execute(WatchExec)
  }

  let service: String
  let path: String
  let action: Action
  private let physicalPath: String
  private let include: WatchPatterns?
  private let ignore: WatchPatterns
  private let dockerIgnore: WatchDockerIgnore?
  private let bindSources: [String]
  private let projectFiles: Set<String>
  private let ignoresRoot: Bool

  init?(
    service: String, rule: Value, config: Value, project: Project, dockerIgnore: WatchDockerIgnore?
  ) throws {
    let field = "service \(service) develop.watch"
    guard let value = rule["path"].string, !value.isEmpty, !value.contains("\0") else {
      throw ComposeError("\(field) requires a local path")
    }
    let path = watchResolve(absolutePath(value, relativeTo: project.directory))
    self.path = path
    physicalPath = watchResolve(path, physical: true)
    self.service = service
    self.dockerIgnore = dockerIgnore
    let projectPath = project.directory.resolvingSymlinksInPath().path
    let prefix = projectPath == "/" ? "/" : projectPath + "/"
    let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : ""
    ignoresRoot =
      Self.ignored.matches(relative)
      || Self.ignored.matches((path as NSString).lastPathComponent)
    projectFiles = Set(
      project.files.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
    bindSources = try config["volumes"].array.compactMap { mount -> String? in
      guard let key = mount["source"].string else { return nil }
      if mount["type"] == "bind" { return key }
      guard mount["type"] == "volume", let binding = try project.bindVolume(key) else { return nil }
      return try binding.mountPath(subpath: mount["volume"]["subpath"].string ?? "")
    }
    .map {
      watchResolve(absolutePath($0, relativeTo: project.directory))
    }
    let includePatterns = rule["include"].strings
    include =
      includePatterns.isEmpty ? nil : try WatchPatterns(includePatterns, absolutePaths: true)
    ignore = try WatchPatterns(rule["ignore"].strings, absolutePaths: true)
    let name = rule["action"].string ?? ""
    switch name {
    case "rebuild":
      guard !config["build"].isNull else {
        throw ComposeError("\(field) rebuild requires a build configuration")
      }
      action = .rebuild
    case "restart": action = .restart
    case "sync", "sync+restart", "sync+exec":
      if bindSources.contains(where: { watchContains($0, path) }) {
        warn("watch: skipping \(path) for \(service) because it is already bind-mounted")
        return nil
      }
      let target = try watchTarget(rule["target"].string, field: field)
      _ = try Self.writableMount(
        target, mounts: WatchMount.configured(for: config, in: project),
        readOnly: config["read_only"].bool == true, service: service)
      let followUp: FollowUp?
      switch name {
      case "sync+restart": followUp = .restart
      case "sync+exec":
        followUp = .execute(try WatchExec(rule["exec"], service: service))
      default: followUp = nil
      }
      action = .sync(target: target, followUp: followUp, initial: rule["initial_sync"].bool == true)
    default: throw ComposeError("\(field) has unsupported action '\(name)'")
    }
    if let entry = try WatchFile.read(path), !entry.isDirectory && !entry.isRegular {
      throw ComposeError("\(field) path is not a regular file or directory: \(path)")
    }
  }

  private static let ignored = try! WatchPatterns([
    "**/.git", "**/.DS_Store", "**/*___jb_old___", "**/*___jb_tmp___", "**/.idea",
    "**/.#*", "**/#*#", "**/4913", "**/*~", "**/.*.swp", "**/.*.swx", "**/.*.swo",
    "**/.*.swn", "**/.*.kate-swp", "**/*-go-tmp-umask",
  ])

  func snapshot() throws -> [String: WatchFile] {
    guard !ignoresRoot, let root = try WatchFile.read(path),
      URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path
    else { return [:] }
    var entries: [String: WatchFile] = [:]
    if (root.isRegular || root.isDirectory)
      && includes(path, relative: (path as NSString).lastPathComponent)
    {
      entries[path] = root
    }
    guard root.isDirectory else { return entries }

    var folders = [path]
    while let folder = folders.popLast() {
      let children: [String]
      do {
        children = try FileManager.default.contentsOfDirectory(atPath: folder)
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        continue
      }
      for child in children {
        let candidate = watchJoin(folder, child)
        let relative = relativePath(candidate)
        guard let entry = try WatchFile.read(candidate) else { continue }
        if entry.isDirectory {
          if !Self.ignored.excludesTree(relative)
            && !ignore.excludesTree(relative, absolutePath: candidate)
            && dockerIgnore?.matches(candidate, entireTree: true) != true
          {
            folders.append(candidate)
            if includes(candidate, relative: relative) {
              entries[candidate] = entry
            }
          }
        } else if entry.isRegular && includes(candidate, relative: relative) {
          entries[candidate] = entry
        }
      }
    }
    return entries
  }

  private func includes(_ candidate: String, relative: String) -> Bool {
    (include?.matches(relative, absolutePath: candidate) ?? true)
      && !ignore.matches(relative, absolutePath: candidate)
      && !Self.ignored.matches(relative) && dockerIgnore?.matches(candidate) != true
  }

  private static let initialSyncExcludedNames: Set<String> = [
    "Dockerfile", "compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml",
    "compose.override.yaml", "compose.override.yml", "docker-compose.override.yaml",
    "docker-compose.override.yml",
  ]

  func shouldInitiallySync(_ source: String) -> Bool {
    let name = (source as NSString).lastPathComponent
    return !Self.initialSyncExcludedNames.contains(name) && dockerIgnore?.dockerfileName != name
      && !projectFiles.contains(source) && !bindSources.contains { watchContains($0, source) }
  }

  func destination(_ source: String, target: String) -> String {
    source == path ? target : watchJoin(target, relativePath(source))
  }

  func sourceWasRemoved(_ source: String) throws -> Bool {
    let candidate = source == path ? physicalPath : watchJoin(physicalPath, relativePath(source))
    return try WatchFile.wasRemoved(candidate)
  }

  private func relativePath(_ source: String) -> String {
    String(source.dropFirst(path == "/" ? 1 : path.count + 1))
  }

  static func writableMount(
    _ target: String, mounts: [WatchMount], readOnly: Bool, service: String
  ) throws -> String? {
    var writable: String?
    for mount in mounts + WatchMount.reserved {
      let path = mount.path
      let inside = watchContains(path, target)
      guard inside || watchContains(target, path) else { continue }
      guard inside, mount.storage != nil, writable == nil else {
        throw ComposeError(
          "watch sync target \(target) overlaps mount or reserved path \(path) for \(service)")
      }
      writable = path
    }
    if readOnly && writable == nil {
      throw ComposeError(
        "watch sync target \(target) is on the read-only root filesystem for \(service)")
    }
    return writable
  }
}

struct WatchMount {
  enum Storage: Equatable {
    case volume(String)
    case tmpfs
  }

  let path: String
  let storage: Storage?

  init(_ path: String, storage: Storage? = nil) {
    self.path = (path as NSString).standardizingPath
    self.storage = storage
  }

  static let reserved = [
    "/dev", "/proc", "/sys", "/etc/hosts", "/etc/hostname", "/etc/resolv.conf",
  ].map { WatchMount($0) }

  static func configured(for config: Value, in project: Project) throws -> [WatchMount] {
    let volumes = try config["volumes"].array.compactMap { mount -> WatchMount? in
      guard let path = mount["target"].string else { return nil }
      if mount["read_only"].bool == true { return WatchMount(path) }
      if mount["type"] == "tmpfs" { return WatchMount(path, storage: .tmpfs) }
      if mount["type"] == "volume",
        let source = mount["source"].string, !source.isEmpty,
        let volume = project.model["volumes"].object[source], volume["external"].bool != true,
        try project.bindVolume(source) == nil
      {
        return WatchMount(
          path, storage: .volume(volume["name"].string ?? "\(project.name)_\(source)"))
      }
      return WatchMount(path)
    }
    let tmpfs = config["tmpfs"].strings.map { spec in
      let fields = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      let readOnly = fields.dropFirst().first?.split(separator: ",").contains("ro") == true
      return WatchMount(String(fields[0]), storage: readOnly ? nil : .tmpfs)
    }
    let files = ["configs", "secrets"].flatMap { kind in
      config[kind].array.compactMap { mount -> WatchMount? in
        guard let path = mount["target"].string ?? mount["source"].string else { return nil }
        return WatchMount(
          path.hasPrefix("/") ? path : (kind == "configs" ? "/" : "/run/secrets/") + path)
      }
    }
    return volumes + tmpfs + files
  }

  static func observed(in config: Value, matching configured: [WatchMount]) -> [WatchMount] {
    let volumes = config["mounts"].array.compactMap { mount -> WatchMount? in
      guard let path = mount["destination"].string else { return nil }
      guard !mount["options"].strings.contains("ro") else { return WatchMount(path) }
      let kind = mount["type"]
      let storage: Storage? =
        kind["volume"]["name"].string.map(Storage.volume) ?? (kind["tmpfs"].isNull ? nil : .tmpfs)
      let observed = WatchMount(path, storage: storage)
      return configured.contains { $0.path == observed.path && $0.storage == storage }
        ? observed : WatchMount(path)
    }
    let protected =
      config["maskedPaths"].strings + config["readonlyPaths"].strings
      + config["publishedSockets"].array.compactMap { $0["containerPath"].string }
      + (config["ssh"].bool == true ? ["/var/host-services/ssh-auth.sock"] : [])
    return volumes + protected.map { WatchMount($0) }
  }
}

struct WatchFile: Equatable {
  enum Kind {
    case directory
    case regular
    case other
  }

  let kind: Kind
  var isDirectory: Bool { kind == .directory }
  var isRegular: Bool { kind == .regular }
  private let device: dev_t
  private let inode: ino_t
  private let mode: mode_t
  private let size: off_t
  private let modified: Int
  private let modifiedNanoseconds: Int
  private let changed: Int
  private let changedNanoseconds: Int

  private init(_ info: stat) {
    let kind: Kind
    switch info.st_mode & S_IFMT {
    case S_IFDIR: kind = .directory
    case S_IFREG: kind = .regular
    default: kind = .other
    }
    self.kind = kind
    let isDirectory = kind == .directory
    device = info.st_dev
    inode = info.st_ino
    mode = info.st_mode
    size = isDirectory ? 0 : info.st_size
    modified = isDirectory ? 0 : info.st_mtimespec.tv_sec
    modifiedNanoseconds = isDirectory ? 0 : info.st_mtimespec.tv_nsec
    changed = isDirectory ? 0 : info.st_ctimespec.tv_sec
    changedNanoseconds = isDirectory ? 0 : info.st_ctimespec.tv_nsec
  }

  static func read(_ path: String) throws -> WatchFile? {
    var info = stat()
    if lstat(path, &info) == 0 { return WatchFile(info) }
    let code = errno
    if code == ENOENT || code == ENOTDIR { return nil }
    throw ComposeError("cannot watch \(path): \(String(cString: strerror(code)))")
  }

  static func wasRemoved(_ path: String) throws -> Bool {
    var components = path.split(separator: "/")[...]
    var prefix = "/"
    while let component = components.popFirst() {
      prefix = watchJoin(prefix, String(component))
      guard let file = try read(prefix) else { return true }
      if file.isRegular { return !components.isEmpty }
      guard file.isDirectory else { return false }
    }
    return false
  }
}

struct WatchExec {
  private let arguments: [String]
  private let command: [String]
  private let environment: ExecEnvironment

  init(_ value: Value, service: String) throws {
    let field = "service \(service) develop.watch sync+exec"
    guard value["privileged"].bool != true else {
      throw ComposeError("\(field) cannot request privileged execution with Apple container")
    }
    let command = value["command"].strings
    guard command.first?.isEmpty == false, !command.contains(where: { $0.contains("\0") }) else {
      throw ComposeError("\(field) requires a valid exec.command")
    }
    self.command = command
    var args: [String] = []
    for (key, flag) in [("user", "--user"), ("working_dir", "--workdir")] {
      if let value = value[key].string {
        guard !value.isEmpty, !value.contains("\0") else {
          throw ComposeError("\(field) has invalid exec.\(key)")
        }
        args += [flag, value]
      }
    }
    environment = try ExecEnvironment(
      value["environment"].object.filter { !$0.value.isNull }, path: "\(field).exec.environment")
    arguments = args
  }

  func apply(to container: ContainerRecord, cli: AppleCLI) throws {
    try cli.run(environment.invocation(for: container, options: arguments, command: command))
  }
}

private func watchTarget(_ raw: String?, field: String) throws -> String {
  guard let raw, raw.hasPrefix("/"), !raw.contains("\0"),
    !raw.split(separator: "/").contains("..")
  else {
    throw ComposeError("\(field) sync requires an absolute container target without '..'")
  }
  return "/" + raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
}

private func watchResolve(_ path: String, physical: Bool = false) -> String {
  var ancestor = URL(fileURLWithPath: path)
  var missing: [String] = []
  while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
    missing.append(ancestor.lastPathComponent)
    ancestor.deleteLastPathComponent()
  }
  let root: String
  if physical, let resolved = realpath(ancestor.path, nil) {
    defer { free(resolved) }
    root = String(cString: resolved)
  } else {
    root = ancestor.resolvingSymlinksInPath().path
  }
  return missing.reversed().reduce(root, watchJoin)
}

private func watchContains(_ directory: String, _ path: String) -> Bool {
  directory == "/" || directory == path || path.hasPrefix(directory + "/")
}

private func watchJoin(_ directory: String, _ name: String) -> String {
  directory == "/" ? "/" + name : directory + "/" + name
}
