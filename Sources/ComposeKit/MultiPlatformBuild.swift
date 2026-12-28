import ContainerizationOCI
import Foundation

extension ImageBuild {
  func buildPlatforms(
    _ platforms: [ImagePlatform], arguments: [String], in directory: URL, cli: AppleCLI,
    quiet: Bool
  ) throws {
    let store = try StoredImageConfig(cli: cli)
    let prefix = "docker.io/container-compose/build:" + UUID().uuidString.lowercased()
    var temporary: [String] = []
    defer {
      if !temporary.isEmpty {
        do {
          _ = try cli.boundedControl().capture(["image", "delete", "--force", "--"] + temporary)
        } catch {
          let message =
            "could not remove temporary build tags: " + temporary.joined(separator: ", ")
          cli.progressWarning(message, resource: .service(service), text: message)
        }
      }
    }

    // Apple's 0.13.3 builder shim can crash when one solve shares options across platforms.
    var manifests: [Descriptor] = []
    for (index, platform) in platforms.enumerated() {
      let tag = "\(prefix)-\(index)"
      temporary.append(tag)
      let command = ["build", "--tag", tag, "--platform", platform.description] + arguments
      try cli.runProgressCommand(command, quiet: quiet)
      let output = try cli.json(["image", "inspect", tag])
      guard let digest = output.array.first?["configuration"]["descriptor"]["digest"].string else {
        throw ComposeError("missing build output for \(platform)")
      }
      manifests.append(try store.buildManifest(image: digest, platform: platform))
    }

    // Image load reuses the manifests and layers pinned by the temporary tags.
    let layout = directory.appendingPathComponent("layout")
    let blobs = layout.appendingPathComponent("blobs/sha256")
    try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    let index = try ContentWriter(for: blobs).create(
      from: ContainerizationOCI.Index(manifests: manifests))
    let root = Descriptor(
      mediaType: MediaTypes.index, digest: index.digest.digestString, size: index.size)
    let combined = "\(prefix)-index"
    let archive = try OCIImageLayout.archive(root, named: combined, in: layout)
    temporary.append(combined)
    try cli.runProgressCommand(["image", "load", "--input", archive.path], quiet: quiet)
    let loaded = try cli.json(["image", "inspect", combined]).array.first
    guard let loaded, loaded["configuration"]["descriptor"]["digest"].string == root.digest,
      Set(loaded["variants"].array.compactMap { $0["digest"].string })
        == Set(manifests.map(\.digest))
    else { throw ComposeError("incomplete multi-platform image for service \(service)") }
    for tag in tags {
      try cli.runProgressCommand(["image", "tag", "--", combined, tag.reference], quiet: quiet)
    }
  }
}
