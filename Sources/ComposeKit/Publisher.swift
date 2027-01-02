import ContainerizationOCI
import Foundation

struct Publisher {
  let options: Options

  func run() async throws {
    guard options.arguments.count == 1, let argument = options.arguments.first else {
      throw ComposeError("usage: container compose publish [OPTIONS] REPOSITORY[:TAG]", code: 2)
    }
    let version = options.value("oci-version") ?? ""
    guard ["", "1.0", "1.1"].contains(version) else {
      throw ComposeError("--oci-version expects 1.0 or 1.1")
    }
    let pluginPath = options.value("oci-plugin")
    let tokenOrigin = options.value("oci-token-origin")
    if tokenOrigin != nil && pluginPath == nil {
      throw ComposeError("--oci-token-origin requires --oci-plugin")
    }
    if pluginPath != nil && options.has("app") {
      throw ComposeError("--oci-plugin currently supports project artifacts without --app")
    }
    let ref = try OCIReference(argument)
    guard !ref.pinned else { throw ComposeError("publish requires a tag, not a digest") }
    var loading = options
    loading.flags["profile"] = ["*"]
    let sources = PublishSources(withEnvironment: options.has("with-env"))
    let project = try await ProjectLoader(options: loading).load(publication: sources)
    var layers = try sources.layers(for: project, confirmed: options.has("yes"))
    try ComposeMedia.validateSizes(layers.map(\.descriptor))
    let application = options.has("app")
    let resolve = application || options.has("resolve-image-digests")
    if options.has("dry-run") {
      warn(
        "[dry-run] publish \(argument) with \(layers.count) source layers\(resolve ? " and image digests" : "")"
      )
      return
    }
    let insecure = options.has("insecure-publish")
    let registry = try OCIRegistry(ref, insecure: insecure)
    let cli = AppleCLI(options: options)
    let plugin: OCIPluginTransport?
    if let pluginPath {
      plugin = try await registry.pluginTransport(
        path: pluginPath, tokenOrigin: tokenOrigin, cli: cli)
    } else {
      plugin = nil
    }
    func push(_ blob: OCIBlob, tag: String? = nil) async throws {
      if let plugin {
        try cli.withInterruptibleCommands { supervised in
          try plugin.push(
            blob.bytes, digest: blob.descriptor.digest, size: blob.descriptor.size,
            mediaType: tag == nil ? nil : blob.descriptor.mediaType, tag: tag,
            check: supervised.checkInterruption)
        }
      } else {
        try await registry.push(blob, tag: tag ?? "")
      }
    }
    let engine = Engine(project: project, options: options, cli: cli)
    let imagesToPush = try engine.pushTargets(project.order([]), policy: .publish)
    try await engine.pushImages(
      imagesToPush, policy: .publish, insecureDomain: insecure ? ref.domain : nil)
    var images: [ApplicationImage] = []
    if resolve {
      let result = try await imageOverride(
        project, registry: registry, insecure: insecure, application: application)
      try sources.addImageOverrides(result.override, for: project, to: &layers)
      try ComposeMedia.validateSizes(layers.map(\.descriptor))
      images = result.images
    }
    for blob in layers { try await push(blob) }
    let configuration = Data("{}".utf8)
    let config = OCIBlob(
      configuration, type: version == "1.0" ? ComposeMedia.legacyConfig : MediaTypes.emptyJSON)
    try await push(config)
    func manifest(legacy: Bool) throws -> OCIBlob {
      let type = legacy ? nil : ComposeMedia.project
      let descriptor =
        legacy
        ? OCIBlob(configuration, type: ComposeMedia.legacyConfig).descriptor : config.descriptor
      let value = Manifest(
        config: descriptor, layers: layers.map(\.descriptor),
        annotations: ["org.opencontainers.image.created": Date().ISO8601Format()],
        artifactType: type)
      return try OCIBlob(value, type: MediaTypes.imageManifest, artifact: type)
    }
    var content = try manifest(legacy: version == "1.0")
    let host = Reference.resolveDomain(domain: ref.domain)
    var manifestURL = URLComponents(string: "\(insecure ? "http" : "https")://\(host)")
    manifestURL?.path = "/v2/\(ref.repository)/manifests/\(ref.identifier)"
    do {
      try await push(content, tag: ref.identifier)
    } catch {
      guard version.isEmpty else { throw error }
      switch error {
      case is OCIPluginTransport.TagRejected:
        break
      case RegistryClient.Error.invalidStatus(let url, let status, _)
      where plugin == nil && url == manifestURL?.url?.absoluteString
        && (400..<500).contains(status.code) && ![401, 403, 407].contains(status.code):
        break
      default:
        throw error
      }
      warn("The registry rejected OCI 1.1. Retrying with OCI 1.0")
      content = try manifest(legacy: true)
      try await push(content, tag: ref.identifier)
    }
    if application {
      var transfer = OCIImageTransfer(to: registry)
      for image in images {
        try await transfer.copy(image.descriptor, from: .registry(image.source))
      }
      try await registry.pushApplication(images.map { $0.descriptor }, subject: content.descriptor)
    }
    print("Published \(argument) at \(ref.qualified)@\(content.descriptor.digest)")
  }

  private typealias ApplicationImage = (source: OCIRegistry, descriptor: Descriptor)

  private func imageOverride(
    _ project: Project, registry: OCIRegistry, insecure: Bool, application: Bool
  ) async throws -> (override: Value, images: [ApplicationImage]) {
    var override: Value = [:]
    var images: [ApplicationImage] = []
    for kind in ["services", "jobs"] {
      for (key, entry) in project.model[kind].object.sorted(by: { $0.key < $1.key }) {
        guard let image = entry["image"].string else { continue }
        let reference = try OCIReference(image)
        let digest: String
        if reference.pinned && !application {
          digest = reference.identifier
        } else {
          let http = insecure && reference.domain == registry.reference.domain
          let source = try OCIRegistry(reference, insecure: http)
          let descriptor = try await source.resolve()
          digest = descriptor.digest
          if application {
            images.append((source, descriptor))
          }
        }
        override[kind][key] = ["image": .string(reference.qualified + "@" + digest)]
      }
    }
    return (override, images)
  }
}
