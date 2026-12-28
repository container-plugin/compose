import Darwin
import Foundation

struct ProviderRegistration: Codable, Equatable {
  let type: String
  let origin: String
  let executable: String
  let inventoryCleanup: Bool

  func verify(_ service: ProviderService, origin: String?, executable: String) throws {
    guard type == service.type, origin == nil || self.origin == origin,
      self.executable == executable
    else {
      throw ComposeError(
        "provider \(service.name) belongs to a different project definition or executable")
    }
  }
}

struct ProviderState {
  let project: Project

  var origin: String {
    digest(
      ([project.directory.resolvingSymlinksInPath().path] + project.configFiles).joined(
        separator: "\0"))
  }

  private var directory: URL {
    FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
      .appendingPathComponent(
        "Library/Application Support/container-compose/providers", isDirectory: true)
  }

  private var filename: String { digest(project.name) + ".json" }

  func registrations() throws -> [String: ProviderRegistration] {
    guard let folder = try openDirectory() else { return [:] }
    defer { close(folder) }
    let fd = openat(folder, filename, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return [:] }
    guard fd >= 0 else {
      throw ComposeError("cannot open saved providers for project \(project.name)")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var file = stat()
    guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
      file.st_uid == geteuid(), file.st_mode & 0o077 == 0, file.st_nlink == 1,
      file.st_size <= 1024 * 1024
    else { throw ComposeError("saved providers for project \(project.name) are unsafe to read") }
    let data = try handle.readToEnd() ?? Data()
    do {
      return try JSONDecoder().decode([String: ProviderRegistration].self, from: data)
    } catch {
      throw ComposeError("cannot read saved providers for project \(project.name)")
    }
  }

  func save(_ items: [String: ProviderRegistration]) throws {
    if items.isEmpty {
      guard let folder = try openDirectory() else { return }
      defer { close(folder) }
      guard unlinkat(folder, filename, 0) == 0 || errno == ENOENT else {
        throw ComposeError("cannot remove saved providers for project \(project.name)")
      }
      return
    }
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard let folder = try openDirectory() else {
      throw ComposeError("cannot open provider state directory")
    }
    defer { close(folder) }
    let contents = try JSONEncoder().encode(items)
    try RuntimeFile(
      location: directory.appendingPathComponent(filename), contents: contents, mode: 0o600
    )
    .install()
  }

  private func openDirectory() throws -> Int32? {
    guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else {
      throw ComposeError("provider state directory cannot be a symlink")
    }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw ComposeError("cannot open provider state directory") }
    var folder = stat()
    guard fstat(fd, &folder) == 0, folder.st_uid == geteuid(), folder.st_mode & 0o077 == 0 else {
      close(fd)
      throw ComposeError("provider state directory must be private to the current user")
    }
    return fd
  }

  func registration(
    _ service: ProviderService, config: Value, executable: String, permitsInventory: Bool
  ) -> ProviderRegistration {
    ProviderRegistration(
      type: service.type, origin: origin, executable: executable,
      inventoryCleanup: permitsInventory && project.remoteFiles.isEmpty
        && !project.files.contains("-")
        && service.options.isEmpty
        && config.object.allSatisfy { $0.key == "provider" || $0.value.isNull })
  }
}

extension Label {
  static let providerDependencies = "com.docker.compose.provider-dependencies"
}

extension Engine {
  func removedProviders(_ registrations: [String: ProviderRegistration]) throws
    -> [String: ProviderRegistration]
  {
    let removed = registrations.filter { name, _ in
      project.disabledServices[name] == nil && !project.hasProvider(name)
    }
    guard !removed.isEmpty else { return [:] }
    let origin = ProviderState(project: project).origin
    let blocked = removed.compactMap { name, registration in
      registration.origin != origin || !registration.inventoryCleanup
        || project.services[name] != nil
        ? name : nil
    }.sorted()
    guard blocked.isEmpty else {
      throw ComposeError(
        "provider teardown needs the original Compose definition for \(blocked.joined(separator: ", ")). Supply it with -f"
      )
    }
    if removesOrphans { return removed }
    for name in removed.keys.sorted() where !ignoresOrphans {
      cli.progressWarning(
        "orphan provider \(name) is still registered. Use --remove-orphans to remove it",
        resource: .service(name), text: "Orphan provider is still registered")
    }
    return [:]
  }

  func recoverProviders(_ known: [String: ProviderRegistration]) throws -> Project {
    var definition = project
    for (name, registration) in known {
      definition.model["services"][name] = [
        "provider": ["type": .string(registration.type)], "command": .null, "entrypoint": .null,
      ]
    }
    let names = Set(known.keys)
    for record in try records() where !record.providerRelay {
      guard let name = record.service, known[name] == nil,
        project.files.isEmpty || project.services[name] != nil
      else { continue }
      let dependencies = (record.labels[Label.providerDependencies] ?? "")
        .split(separator: ",").map(String.init).filter(names.contains)
      for dependency in dependencies {
        definition.model["services"][name]["depends_on"][dependency] = [
          "condition": "service_started"
        ]
      }
    }
    return definition
  }
}
