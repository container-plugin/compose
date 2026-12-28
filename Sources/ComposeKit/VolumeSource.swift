import Foundation

struct VolumeSource {
  static let hashLabel = "com.docker.compose.volume-inheritance-hash"

  enum Kind { case service, container }
  let kind: Kind
  let name: String
  let readOnly: Bool

  init(_ value: String, service: String) throws {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    kind = parts.first == "container" && parts.count > 1 ? .container : .service
    let offset = kind == .container ? 1 : 0
    guard (offset + 1...offset + 2).contains(parts.count), !parts[offset].isEmpty,
      !parts[offset].hasPrefix("-"), !parts[offset].utf8.contains(0)
    else { throw ComposeError("service \(service): invalid volumes_from entry '\(value)'") }
    name = String(parts[offset])
    let access = parts.count == offset + 2 ? parts[offset + 1] : "rw"
    guard ["ro", "rw"].contains(access) else {
      throw ComposeError("service \(service): invalid volumes_from access '\(access)'")
    }
    readOnly = access == "ro"
  }

  func container(_ inventory: [ContainerRecord], project: String) -> ContainerRecord? {
    if kind == .container { return inventory.first { $0.id == name } }
    return inventory.filter { $0.isWorkload(in: project) && $0.service == name && !$0.oneOff }
      .min { ($0.index, $0.id) < ($1.index, $1.id) }
  }
}

enum BindRecursion: String {
  case enabled, writable, readonly

  static func label(for target: String) -> String {
    "com.docker.compose.bind-recursive." + digest(target)
  }
}

struct InheritedVolume {
  enum BindFailure: String {
    case privateRuntime = "overlaps the private Compose runtime directory"
    case unavailable = "is unavailable on the host"
  }

  enum Source {
    case unavailable(String)
    case invalidBind(BindFailure)
    case bind(String, volume: String? = nil, recursion: BindRecursion = .enabled)
    case image(ImageMount.Source)
    case staged(kind: String, contents: Data, mode: UInt16)
    case volume(String)
  }
  let target: String
  let source: Source
  let readOnly: Bool

}
