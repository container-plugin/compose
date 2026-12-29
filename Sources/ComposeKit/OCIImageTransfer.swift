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
  private struct CopiedContent {
    let size: Int64
    var mediaTypes: Set<String> = []
    var indexedTypes: Set<String> = []
    var declaredType: String?
  }

  let destination: OCIRegistry
  private let progress: AppleCLI?
  private let parent: String?
  private var copied: [String: CopiedContent] = [:]

  init(to destination: OCIRegistry, progress: AppleCLI? = nil, parent: String? = nil) {
    self.destination = destination
    self.progress = progress
    self.parent = parent
  }

  mutating func copy(
    _ descriptor: Descriptor, from source: OCIImageSource, tag: String = "", depth: Int = 0,
    indexed: Bool = false
  ) async throws {
    try Task.checkCancellation()
    guard depth <= 16 else { throw ComposeError("image index is nested too deeply") }
    let digest = descriptor.digest
    var content = copied[digest] ?? CopiedContent(size: descriptor.size)
    guard content.size == descriptor.size else {
      throw ComposeError("conflicting OCI descriptor sizes for \(descriptor.digest)")
    }
    if indexed {
      if let declared = content.declaredType, declared != descriptor.mediaType {
        throw ComposeError("unexpected OCI index member type \(descriptor.mediaType) for \(digest)")
      }
      content.indexedTypes.insert(descriptor.mediaType)
    }
    let newMediaType = content.mediaTypes.insert(descriptor.mediaType).inserted
    copied[digest] = content
    guard newMediaType || !tag.isEmpty else { return }
    let children: [Descriptor]
    let indexChildren: Bool
    let data: Data
    switch descriptor.mediaType {
    case MediaTypes.index, MediaTypes.dockerManifestList:
      data = try await source.fetch(descriptor, reusing: destination)
      let index = try OCIDocument<ContainerizationOCI.Index>.decode(
        data, matching: descriptor.mediaType)
      guard index.schemaVersion == 2 else { throw ComposeError("invalid image index") }
      try recordDeclaredType(index.mediaType.isEmpty ? nil : index.mediaType, for: digest)
      if depth == 0, case .store = source,
        let indirect = index.annotations?[AnnotationKeys.containerizationIndexIndirect],
        ["true", "1"].contains(indirect.lowercased())
      {
        guard index.manifests.count == 1, let manifest = index.manifests.first else {
          throw ComposeError("expected one manifest in Apple's indirect image index")
        }
        try await copy(manifest, from: source, tag: tag, depth: depth + 1, indexed: true)
        return
      }
      children = index.manifests
      indexChildren = true
    case MediaTypes.imageManifest, MediaTypes.dockerManifest:
      data = try await source.fetch(descriptor, reusing: destination)
      let manifest = try OCIDocument<Manifest>.decode(data, matching: descriptor.mediaType)
      guard manifest.schemaVersion == 2 else { throw ComposeError("invalid image manifest") }
      try recordDeclaredType(manifest.mediaType, for: digest)
      children = [manifest.config] + manifest.layers
      indexChildren = false
    default:
      guard depth > 0, tag.isEmpty else {
        throw ComposeError("expected an OCI image manifest or index")
      }
      if descriptor.mediaType.hasPrefix("application/vnd.oci.image.layer.nondistributable.")
        || descriptor.mediaType.hasPrefix("application/vnd.docker.image.rootfs.foreign.")
      {
        return
      }
      try await source.sendLayer(descriptor, to: destination)
      if let progress {
        let id = String(descriptor.digest.dropFirst("sha256:".count).prefix(12))
        progress.resourceProgress(id, parent: parent, status: .done, text: "Pushed")
      }
      return
    }
    for child in children {
      try await copy(child, from: source, depth: depth + 1, indexed: indexChildren)
    }
    try Task.checkCancellation()
    try await destination.push(OCIBlob(data, type: descriptor.mediaType), tag: tag)
  }

  private mutating func recordDeclaredType(_ mediaType: String?, for digest: String) throws {
    guard let mediaType else { return }
    if let indexed = copied[digest]?.indexedTypes.first(where: { $0 != mediaType }) {
      throw ComposeError("unexpected OCI index member type \(indexed) for \(digest)")
    }
    copied[digest]?.declaredType = mediaType
  }
}
