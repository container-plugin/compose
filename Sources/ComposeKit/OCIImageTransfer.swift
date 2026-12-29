import ContainerizationArchive
import ContainerizationOCI
import Foundation

struct OCIImageLayout {
  let directory: URL
  let image: Descriptor

  static func archive(_ image: Descriptor, named reference: String, in layout: URL) throws -> URL {
    var root = image
    let keys = [
      AnnotationKeys.openContainersImageName, AnnotationKeys.containerdImageName,
      AnnotationKeys.containerizationImageName,
    ]
    root.annotations = Dictionary(uniqueKeysWithValues: keys.map { ($0, reference) })
    let encoder = JSONEncoder()
    try encoder.encode(["imageLayoutVersion": "1.0.0"])
      .write(to: layout.appendingPathComponent("oci-layout"))
    try encoder.encode(ContainerizationOCI.Index(manifests: [root]))
      .write(to: layout.appendingPathComponent("index.json"))
    let archive = layout.deletingLastPathComponent().appendingPathComponent("image.tar")
    let tar = try ArchiveWriter(format: .pax, filter: .none, file: archive)
    try tar.archiveDirectory(layout)
    try tar.finishEncoding()
    return archive
  }

  init(_ target: ImageTarget, directory: URL, cli: AppleCLI) throws {
    self.directory = directory
    let archive = directory.appendingPathComponent("image.tar")
    var arguments = ["image", "save", "--output", archive.path]
    if let platform = target.platform { arguments += ["--platform", platform.description] }
    _ = try cli.capture(arguments + [target.reference])
    let reader = try ArchiveReader(file: archive)
    guard try reader.extractContents(to: directory).isEmpty else {
      throw ComposeError("invalid paths in exported image \(target.description)")
    }
    try FileManager.default.removeItem(at: archive)
    let index: ContainerizationOCI.Index = try LocalContent(
      path: directory.appendingPathComponent("index.json")
    ).decode()
    guard index.schemaVersion == 2, index.manifests.count == 1, let root = index.manifests.first
    else {
      throw ComposeError("expected a single image in the export of \(target.description)")
    }
    image = root
  }

  func content(_ descriptor: Descriptor) throws -> LocalContent {
    let hash = try ParsedDigest(parsing: descriptor.digest)
    let root = directory.appendingPathComponent("blobs/sha256")
    let content = try LocalContent(path: hash.path(in: root))
    guard try content.size() == descriptor.size, try ParsedDigest(content.digest()) == hash else {
      throw ComposeError("invalid image content for \(descriptor.digest)")
    }
    return content
  }
}

enum OCIImageSource {
  case registry(OCIRegistry)
  case store(StoredImageBlobs)

  func fetch(_ descriptor: Descriptor, reusing destination: OCIRegistry) async throws -> Data {
    switch self {
    case .registry(let registry):
      return try await registry.fetch(descriptor)
    case .store(let store):
      do {
        return try store.document(descriptor)
      } catch is StoredImageBlobs.Missing {
        return try await destination.fetch(descriptor)
      }
    }
  }

  func sendLayer(_ descriptor: Descriptor, to destination: OCIRegistry) async throws {
    switch self {
    case .store(let store):
      try await destination.push(descriptor) {
        try ImageLayerStream(descriptor: descriptor, file: store.reader(descriptor))
      }
    case .registry(let source):
      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: file) }
      let (count, _) = try await source.client.fetchBlob(
        name: source.reference.repository, descriptor: descriptor, into: file, progress: nil)
      guard count == descriptor.size else {
        throw ComposeError("incomplete image layer \(descriptor.digest)")
      }
      try await destination.push(descriptor) {
        try ImageLayerStream(descriptor: descriptor, file: FileHandle(forReadingFrom: file))
      }
    }
  }
}

struct OCIImageTransfer {
  let destination: OCIRegistry
  private let progress: AppleCLI?
  private let parent: String?
  private var copied: [String: (size: Int64, mediaTypes: Set<String>)] = [:]

  init(to destination: OCIRegistry, progress: AppleCLI? = nil, parent: String? = nil) {
    self.destination = destination
    self.progress = progress
    self.parent = parent
  }

  mutating func copy(
    _ descriptor: Descriptor, from source: OCIImageSource, tag: String = "", depth: Int = 0
  ) async throws {
    try Task.checkCancellation()
    guard depth <= 16 else { throw ComposeError("image index is nested too deeply") }
    if let size = copied[descriptor.digest]?.size, size != descriptor.size {
      throw ComposeError("conflicting OCI descriptor sizes for \(descriptor.digest)")
    }
    let newMediaType = copied[descriptor.digest, default: (descriptor.size, [])]
      .mediaTypes.insert(descriptor.mediaType).inserted
    guard newMediaType || !tag.isEmpty else { return }
    let children: [Descriptor]
    let data: Data
    switch descriptor.mediaType {
    case MediaTypes.index, MediaTypes.dockerManifestList:
      data = try await source.fetch(descriptor, reusing: destination)
      let index = try OCIDocument<ContainerizationOCI.Index>.decode(
        data, matching: descriptor.mediaType)
      guard index.schemaVersion == 2 else { throw ComposeError("invalid image index") }
      if depth == 0, case .store = source,
        let indirect = index.annotations?[AnnotationKeys.containerizationIndexIndirect],
        ["true", "1"].contains(indirect.lowercased())
      {
        guard index.manifests.count == 1, let manifest = index.manifests.first else {
          throw ComposeError("expected one manifest in Apple's indirect image index")
        }
        try await copy(manifest, from: source, tag: tag, depth: depth + 1)
        return
      }
      children = index.manifests
    case MediaTypes.imageManifest, MediaTypes.dockerManifest:
      data = try await source.fetch(descriptor, reusing: destination)
      let manifest = try OCIDocument<Manifest>.decode(data, matching: descriptor.mediaType)
      guard manifest.schemaVersion == 2 else { throw ComposeError("invalid image manifest") }
      children = [manifest.config] + manifest.layers
    default:
      guard depth > 0, tag.isEmpty else {
        throw ComposeError("expected an OCI image manifest or index")
      }
      try await source.sendLayer(descriptor, to: destination)
      if let progress {
        let id = String(descriptor.digest.dropFirst("sha256:".count).prefix(12))
        progress.resourceProgress(id, parent: parent, status: .done, text: "Pushed")
      }
      return
    }
    for child in children {
      try await copy(child, from: source, depth: depth + 1)
    }
    try Task.checkCancellation()
    try await destination.push(OCIBlob(data, type: descriptor.mediaType), tag: tag)
  }
}
