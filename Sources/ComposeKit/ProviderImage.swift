import Foundation

final class ProviderBuildImages {
  let services: [ProviderService]
  private(set) var staged: [String: String] = [:]

  init(_ services: [ProviderService]) {
    self.services = services
  }

  func stage(_ service: String, platform: ImagePlatform?) throws -> ImageTarget {
    let reference = "compose-provider.invalid/image:" + UUID().uuidString.lowercased()
    staged[service] = reference
    return try ImageTarget(reference, platform: platform)
  }

  func release(using cli: AppleCLI) {
    guard !staged.isEmpty, !cli.dryRun else { return }
    do {
      _ = try cli.boundedControl().capture(
        ["image", "delete", "--force", "--"] + staged.values.sorted())
    } catch {
      cli.progressWarning(
        "could not remove temporary provider image tags: \(error)",
        resource: .compose, text: "Provider image cleanup failed")
    }
  }
}

struct ProviderImage: Sendable {
  static let argumentNames = ["image", "source", "policy", "digest", "created"]

  enum Source: String {
    case registry, local
  }

  let reference: String
  let platform: ImagePlatform?
  let source: Source
  let policy: String
  let stagedReference: String?

  func arguments(cli: AppleCLI) -> [String] {
    var arguments = [
      "--image=\(reference)", "--source=\(source.rawValue)", "--policy=\(policy)",
    ]
    guard let output = try? cli.json(["image", "inspect", stagedReference ?? reference]),
      let image = output.array.first
    else { return arguments }
    let variants = image["variants"].array
    let variant: Value?
    if let platform {
      variant = variants.first { variant in
        let candidate = variant["platform"]
        let components = [candidate["os"], candidate["architecture"], candidate["variant"]]
        let value = components.compactMap(\.string).joined(separator: "/")
        return (try? ImagePlatform(value)) == platform
      }
    } else {
      variant = variants.count == 1 ? variants.first : nil
    }
    let config = image["configuration"]
    if let digest = variant?["digest"].string ?? config["descriptor"]["digest"].string,
      !digest.isEmpty
    {
      arguments.append("--digest=\(digest)")
      if let date = variant?["config"]["created"].string ?? config["creationDate"].string,
        !date.isEmpty, date != "1970-01-01T00:00:00Z"
      {
        arguments.append("--created=\(date)")
      }
    }
    return arguments
  }

  func send(_ requested: String, platform: String?, to pipe: FileHandle, cli: AppleCLI) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let image: FileHandle
    do {
      guard requested == reference else {
        throw ComposeError("provider can only request its service image")
      }
      let requestedPlatform = try platform.flatMap { $0.isEmpty ? nil : try ImagePlatform($0) }
      if let requestedPlatform, let configured = self.platform, requestedPlatform != configured {
        throw ComposeError("requested platform does not match the service platform")
      }
      let target = try ImageTarget(
        stagedReference ?? reference, platform: requestedPlatform ?? self.platform)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let archive: URL
      if stagedReference != nil {
        let layout = directory.appendingPathComponent("layout")
        try FileManager.default.createDirectory(at: layout, withIntermediateDirectories: false)
        let saved = try OCIImageLayout(target, directory: layout, cli: cli)
        archive = try OCIImageLayout.archive(saved.image, named: reference, in: layout)
      } else {
        archive = directory.appendingPathComponent("image.tar")
        var arguments = ["image", "save", "--output", archive.path]
        if let platform = target.platform { arguments += ["--platform", platform.description] }
        _ = try cli.capture(arguments + [target.reference])
      }
      image = try FileHandle(forReadingFrom: archive)
    } catch {
      try write(["type": "image-stream", "error": String(describing: error)], to: pipe)
      return
    }
    defer { try? image.close() }
    try write(
      ["type": "image-stream", "encoding": "chunked", "media-type": "application/x-tar"],
      to: pipe)
    while let bytes = try image.read(upToCount: 32 * 1024), !bytes.isEmpty {
      try pipe.write(contentsOf: Data((String(bytes.count, radix: 16) + "\r\n").utf8))
      try pipe.write(contentsOf: bytes)
      try pipe.write(contentsOf: Data("\r\n".utf8))
    }
    try pipe.write(contentsOf: Data("0\r\n".utf8))
  }

  private func write(_ response: [String: String], to pipe: FileHandle) throws {
    let payload = try JSONEncoder().encode(response)
    try pipe.write(contentsOf: payload + Data([0x0a]))
  }
}
