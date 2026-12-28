import Darwin
import Foundation

struct BindVolume: Codable, Equatable, Sendable {
  let name: String
  let source: String
  let readOnly: Bool
  let labels: [String: String]

  static func label(for target: String) -> String {
    "com.docker.compose.bind-volume." + digest(target)
  }

  func mountPath(subpath: String) throws -> String {
    let root = URL(fileURLWithPath: source, isDirectory: true).resolvingSymlinksInPath()
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: root.path, isDirectory: &directory),
      directory.boolValue
    else {
      throw ComposeError("volume \(name): bind source '\(source)' must be an existing directory")
    }
    guard !subpath.isEmpty else { return root.path }
    guard !subpath.hasPrefix("/"), !subpath.utf8.contains(0),
      !subpath.split(separator: "/").contains("..")
    else { throw ComposeError("volume \(name): subpath must be relative to the bind source") }
    let path = root.appendingPathComponent(subpath).resolvingSymlinksInPath()
    guard path.pathComponents.starts(with: root.pathComponents),
      FileManager.default.fileExists(atPath: path.path, isDirectory: &directory),
      directory.boolValue
    else {
      throw ComposeError(
        "volume \(name): subpath must select an existing directory inside the bind source")
    }
    return path.path
  }

  private static var directory: URL {
    Project.runtimeDirectory.appendingPathComponent("bind-volumes", isDirectory: true)
  }

  private static func location(_ name: String) -> URL {
    directory.appendingPathComponent(digest(name)).appendingPathExtension("json")
  }

  static func lookup(_ name: String) throws -> Self? {
    do {
      return try read(location(name))
    } catch CocoaError.fileReadNoSuchFile { return nil }
  }

  private static func read(_ file: URL) throws -> Self {
    let volume = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    guard file.lastPathComponent == location(volume.name).lastPathComponent,
      volume.source.hasPrefix("/"), !volume.source.utf8.contains(0)
    else { throw ComposeError("invalid bind volume registration at \(file.path)") }
    return volume
  }

  static func inventory() throws -> [Self] {
    let entries: [URL]
    do {
      entries = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    } catch CocoaError.fileReadNoSuchFile { return [] }
    return try entries.filter { $0.pathExtension == "json" }.compactMap {
      do { return try read($0) } catch CocoaError.fileReadNoSuchFile { return nil }
    }
  }

  func register() throws {
    let file = Self.location(name)
    let staging = Self.directory.appendingPathComponent(UUID().uuidString)
    try RuntimeFile(location: staging, contents: JSONEncoder().encode(self), mode: 0o600).install()
    defer { _ = unlink(staging.path) }
    // Different projects can request the same physical name under separate project locks.
    guard link(staging.path, file.path) == 0 else {
      throw ComposeError("cannot register bind volume \(name): \(String(cString: strerror(errno)))")
    }
  }

  func unregister() throws {
    guard unlink(Self.location(name).path) == 0 || errno == ENOENT else {
      throw ComposeError("cannot remove bind volume \(name): \(String(cString: strerror(errno)))")
    }
  }
}

extension Project {
  func bindVolume(_ key: String) throws -> BindVolume? {
    let entry = model["volumes"][key]
    let name = volumeName(key)
    if entry["external"].bool == true { return try BindVolume.lookup(name) }
    let options = entry["driver_opts"]
    if let driver = entry["driver"].string, driver != "local" {
      throw ComposeError("unsupported volume driver \(driver) for \(name)")
    }
    let flags = Set(
      (options["o"].string ?? "").split(separator: ",", omittingEmptySubsequences: false))
    guard flags.contains("bind") else {
      if let option = options.object.keys.sorted().first(where: {
        !["size", "journal"].contains($0)
      }) {
        throw ComposeError(
          "volume \(name): unsupported driver_opts.\(option) for the Apple disk driver")
      }
      return nil
    }
    for field in options.object.keys.sorted() where !["type", "o", "device"].contains(field) {
      throw ComposeError("volume \(name): unsupported driver_opts.\(field) for a bind volume")
    }
    guard ["", "none", "bind"].contains(options["type"].string ?? "") else {
      throw ComposeError("volume \(name): unsupported driver_opts.type for a bind volume")
    }
    if let flag = flags.subtracting(["bind", "ro", "rw"]).sorted().first {
      throw ComposeError("volume \(name): unsupported bind option '\(flag)'")
    }
    guard !flags.isSuperset(of: ["ro", "rw"]) else {
      throw ComposeError("volume \(name): conflicting ro and rw options")
    }
    guard let device = options["device"].string, !device.isEmpty, !device.utf8.contains(0) else {
      throw ComposeError("volume \(name): a bind volume requires driver_opts.device")
    }
    let labels = try resourceLabels(kind: "volume", key: key, entry: entry)
    let source = URL(fileURLWithPath: absolutePath(device, relativeTo: directory))
      .resolvingSymlinksInPath().path
    return BindVolume(
      name: name, source: source,
      readOnly: flags.contains("ro"), labels: labels)
  }
}

extension ContainerRecord {
  func volumeName(for mount: Value) -> String? {
    if let name = mount["type"]["volume"]["name"].string { return name }
    guard let target = mount["destination"].string, !mount["type"]["virtiofs"].isNull else {
      return nil
    }
    return labels[BindVolume.label(for: target)]
  }
}
