import ArgumentParser
import ContainerAPIClient
import ContainerResource
import Foundation

struct NativeMount: Codable, Sendable {
  enum Source: Codable {
    case bind(String)
    case volume(String)
    case tmpfs
  }

  let source: Source
  let target: String
  let options: [String]

  func argument() throws -> String {
    let encoder = JSONEncoder()
    // Inherited mounts use the encoded argument as part of the recreation hash.
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(self), as: UTF8.self)
  }

  func resolve() async throws -> Filesystem {
    switch source {
    case .bind(let path):
      let share = Filesystem.virtiofs(source: path, destination: target, options: options)
      try ContainerAPIClient.Parser.validateMount(.filesystem(share))
      return share
    case .volume(let name):
      let disk = try await ClientVolume.inspect(name)
      return .volume(
        name: name, format: disk.format, source: disk.source, destination: target, options: options)
    case .tmpfs:
      return .tmpfs(destination: target, options: options)
    }
  }
}

extension NativeMount: ExpressibleByArgument {
  init?(argument: String) {
    guard let mount = try? JSONDecoder().decode(Self.self, from: Data(argument.utf8)) else {
      return nil
    }
    self = mount
  }
}
