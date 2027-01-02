import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import CryptoKit
import Foundation
import NIOCore

enum ComposeMedia {
  static let project = "application/vnd.docker.compose.project"
  static let file = "application/vnd.docker.compose.file+yaml"
  static let environment = "application/vnd.docker.compose.envfile"
  static let legacyConfig = "application/vnd.docker.compose.config.empty.v1+json"
  static let fileName = "com.docker.compose.file"
  static let environmentName = "com.docker.compose.envfile"
  static let extends = "com.docker.compose.extends"
  static let version = ["com.docker.compose.version": Compose.version]
  static let maximumInputSize: Int64 = 64 * 1024 * 1024

  static func validateSizes(_ layers: [Descriptor]) throws {
    var remaining = maximumInputSize
    for layer in layers {
      guard layer.size >= 0 && layer.size <= remaining else {
        throw ComposeError("Compose artifact exceeds the 64 MiB input limit")
      }
      remaining -= layer.size
    }
  }
}

struct OCIBlob: Sendable {
  let descriptor: Descriptor
  let bytes: Data

  init(_ bytes: Data, type: String, annotations: [String: String]? = nil, artifact: String? = nil) {
    let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    descriptor = Descriptor(
      mediaType: type, digest: "sha256:" + hash, size: Int64(bytes.count),
      annotations: annotations, artifactType: artifact)
    self.bytes = bytes
  }

  init(
    _ value: some Encodable, type: String, annotations: [String: String]? = nil,
    artifact: String? = nil
  ) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    self.init(try encoder.encode(value), type: type, annotations: annotations, artifact: artifact)
  }
}

struct OCIReference: Sendable {
  let domain: String
  let repository: String
  let identifier: String
  let qualified: String
  let pinned: Bool

  init(_ value: String) throws {
    guard let target = try? ImageTarget(value, platform: nil) else {
      throw ComposeError("invalid OCI reference")
    }
    qualified = target.qualifiedName(keepingTag: false)
    let prefix = qualified.prefix { $0 != "/" }
    domain = String(prefix)
    repository = String(qualified.dropFirst(prefix.count + 1))
    guard qualified.utf8.count <= 255 else { throw ComposeError("OCI repository name is too long") }
    if let at = value.lastIndex(of: "@") {
      identifier = String(value[value.index(after: at)...])
      _ = try ParsedDigest(parsing: identifier)
      pinned = true
    } else {
      identifier = String(target.qualifiedName(keepingTag: true).dropFirst(qualified.count + 1))
      pinned = false
    }
  }
}

struct OCIRegistry: Sendable {
  let reference: OCIReference
  let client: RegistryClient
  private let authentication: (any Authentication)?
  private let insecure: Bool

  init(_ reference: OCIReference, insecure: Bool) throws {
    self.reference = reference
    self.insecure = insecure
    let host = Reference.resolveDomain(domain: reference.domain)
    let environment = ProcessInfo.processInfo.environment
    if insecure {
      authentication = nil
    } else if environment["CONTAINER_REGISTRY_HOST"] == host,
      let user = environment["CONTAINER_REGISTRY_USER"],
      let token = environment["CONTAINER_REGISTRY_TOKEN"]
    {
      authentication = BasicAuthentication(username: user, password: token)
    } else {
      do {
        authentication = try KeychainHelper(securityDomain: "com.apple.container.registry").lookup(
          hostname: host)
      } catch KeychainHelper.Error.keyNotFound {
        authentication = nil
      }
    }
    client = try RegistryClient(
      reference: reference.qualified, insecure: insecure, auth: authentication,
      tlsConfiguration: insecure ? nil : TLSUtils.makeEnvironmentAwareTLSConfiguration())
  }

  func pluginTransport(path: String, tokenOrigin: String?, cli: AppleCLI) async throws
    -> OCIPluginTransport
  {
    let host = Reference.resolveDomain(domain: reference.domain)
    let environment = ProcessInfo.processInfo.environment
    let caFile =
      environment["SSL_CERT_FILE"] ?? environment["CURL_CA_BUNDLE"]
      ?? environment["REQUESTS_CA_BUNDLE"]
    let authorization = try await authentication?.token()
    return try cli.withInterruptibleCommands { supervised in
      try OCIPluginTransport(
        path: path, origin: "\(insecure ? "http" : "https")://\(host)",
        repository: reference.repository, tokenOrigin: tokenOrigin, caFile: insecure ? nil : caFile,
        authorization: authorization, check: supervised.checkInterruption)
    }
  }

  func resolve() async throws -> Descriptor {
    try await resolve(reference.identifier)
  }

  private func resolve(_ identifier: String) async throws -> Descriptor {
    let descriptor = try await client.resolve(name: reference.repository, tag: identifier)
    let mediaType = descriptor.mediaType.prefix { $0 != ";" }
      .trimmingCharacters(in: .whitespaces).lowercased()
    return Descriptor(mediaType: mediaType, digest: descriptor.digest, size: descriptor.size)
  }

  func fetch(_ descriptor: Descriptor) async throws -> Data {
    let reader: RegistryClient
    if [ComposeMedia.file, ComposeMedia.environment].contains(descriptor.mediaType),
      descriptor.size > 4 * 1024 * 1024
    {
      try ComposeMedia.validateSizes([descriptor])
      let host = Reference.resolveDomain(domain: reference.domain)
      guard let endpoint = URL(string: "\(insecure ? "http" : "https")://\(host)"),
        let hostname = endpoint.host
      else { throw ComposeError("invalid OCI registry host") }
      reader = RegistryClient(
        host: hostname, scheme: endpoint.scheme, port: endpoint.port,
        authentication: authentication,
        retryOptions: RetryOptions(maxRetries: 3, retryInterval: 1_000_000_000) {
          $0.status.code >= 500
        }, bufferSize: Int(descriptor.size),
        tlsConfiguration: insecure ? nil : TLSUtils.makeEnvironmentAwareTLSConfiguration())
    } else {
      reader = client
    }
    let bytes = try await reader.fetchData(name: reference.repository, descriptor: descriptor)
    guard bytes.count == descriptor.size else {
      throw ComposeError("unexpected OCI content length for \(descriptor.digest)")
    }
    return bytes
  }

  func push(_ blob: OCIBlob, tag: String = "") async throws {
    try await push(blob.descriptor, tag: tag) {
      AsyncStream<ByteBuffer> { continuation in
        continuation.yield(ByteBuffer(bytes: blob.bytes))
        continuation.finish()
      }
    }
  }

  func push<Stream: AsyncSequence & Sendable>(
    _ descriptor: Descriptor, tag: String = "", body: () throws -> Stream
  ) async throws where Stream.Element == ByteBuffer {
    do {
      try await client.push(
        name: reference.repository, ref: tag,
        descriptor: descriptor, streamGenerator: body, progress: nil)
    } catch let error as ContainerizationError where error.isCode(.exists) {
      return
    }
  }

  func pushApplication(_ images: [Descriptor], subject: Descriptor) async throws {
    let index = ContainerizationOCI.Index(
      manifests: images, annotations: ComposeMedia.version, subject: subject,
      artifactType: ComposeMedia.project)
    let application = try OCIBlob(
      index, type: MediaTypes.index, annotations: index.annotations, artifact: index.artifactType)
    try await push(application)
    let referrers = try await client.referrers(name: reference.repository, digest: subject.digest)
    let published = application.descriptor
    let alreadyListed =
      Self.isReferrersList(referrers)
      && referrers.manifests.contains(where: { $0.digest == published.digest })
    if alreadyListed && referrers.mediaType == MediaTypes.index { return }

    // OCI Distribution 1.1 uses a digest-derived tag on registries without a referrers API.
    let tag = subject.digest.replacingOccurrences(of: ":", with: "-")
    let existing: Descriptor?
    do {
      existing = try await resolve(tag)
    } catch RegistryClient.Error.invalidStatus(_, let status, _) where status.code == 404 {
      existing = nil
    }
    var updated: Value = ["schemaVersion": 2, "manifests": []]
    let decoder = JSONDecoder()
    if let existing {
      guard existing.mediaType == MediaTypes.index else {
        throw ComposeError("refusing to replace a non-index referrers tag \(tag)")
      }
      let bytes = try await fetch(existing)
      let list = try OCIDocument<ContainerizationOCI.Index>.decode(
        bytes, matching: existing.mediaType)
      guard Self.isReferrersList(list) else {
        throw ComposeError("invalid OCI referrers list at \(tag)")
      }
      if list.manifests.contains(where: { $0.digest == published.digest }) { return }
      // The typed descriptor omits OCI's embedded data field.
      updated = try decoder.decode(Value.self, from: bytes)
    } else if alreadyListed {
      return
    }
    let entry = try decoder.decode(Value.self, from: JSONEncoder().encode(published))
    updated["mediaType"] = .string(MediaTypes.index)
    updated["manifests"] = .array(updated["manifests"].array + [entry])
    try await push(OCIBlob(updated, type: MediaTypes.index), tag: tag)
  }

  private static func isReferrersList(_ index: ContainerizationOCI.Index) -> Bool {
    index.schemaVersion == 2 && (index.mediaType.isEmpty || index.mediaType == MediaTypes.index)
      && index.subject == nil && index.artifactType == nil
  }
}

struct OCIDocument<Content: Decodable>: Decodable {
  private let mediaType: String?
  private let content: Content

  private enum CodingKeys: String, CodingKey { case mediaType }

  init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    mediaType =
      fields.contains(.mediaType) ? try fields.decode(String.self, forKey: .mediaType) : nil
    content = try Content(from: decoder)
  }

  static func decode(_ data: Data, matching expectedMediaType: String) throws -> Content {
    let document = try JSONDecoder().decode(Self.self, from: data)
    if let mediaType = document.mediaType, mediaType != expectedMediaType {
      throw ComposeError("unexpected OCI media type \(mediaType); expected \(expectedMediaType)")
    }
    return document.content
  }
}
