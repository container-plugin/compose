import ContainerizationOCI
import Foundation

struct InheritedEntrypoint {
  enum Source: String {
    case entrypoint = "Entrypoint"
    case command = "Cmd"
  }

  let service: String
  let image: String
  let platform: String?
  let source: Source

  func arguments(_ arguments: [String], in engine: Engine) throws -> [String] {
    guard let metadata = try engine.imageMetadata(image) else {
      throw error("image is missing after preparation")
    }
    let variants = try metadata["variants"].array.compactMap { variant -> (Platform, Value)? in
      let value = variant["platform"]
      guard case .string(let os) = value["os"],
        case .string(let architecture) = value["architecture"]
      else {
        throw error("image has invalid platform metadata")
      }
      guard os == "linux", architecture != "unknown" else { return nil }
      return (
        .init(arch: architecture, os: os, variant: value["variant"].string),
        variant["config"]["config"]
      )
    }
    let selected: (Platform, Value)?
    if let platform {
      let wanted = try Platform(from: platform)
      selected = variants.first { $0.0 == wanted }
    } else if variants.count == 1 {
      selected = variants.first
    } else {
      let fallback =
        try engine.project.appleDefaultPlatform.map { try Platform(from: $0) }
        ?? .current
      selected = variants.first { $0.0 == fallback }
    }
    guard let (selectedPlatform, config) = selected else {
      throw error("image has no available metadata for the selected platform")
    }
    let process = config[source.rawValue].array
    guard case .string(let executable) = process.first, !executable.isEmpty,
      process.allSatisfy({
        if case .string(let value) = $0 { !value.utf8.contains(0) } else { false }
      })
    else { throw error("image has no valid inherited \(source)") }

    var resolved = Array(arguments.dropLast())
    if platform == nil {
      resolved += ["--platform", selectedPlatform.description]
    }
    resolved += ["--entrypoint=\(executable)", image] + process.dropFirst().compactMap(\.string)
    return resolved
  }

  private func error(_ reason: String) -> ComposeError {
    let target = source == .entrypoint ? "command" : "entrypoint"
    return ComposeError("service \(service): cannot clear image \(target) for \(image): \(reason)")
  }
}

extension ContainerLaunch {
  func resolvingEntrypoint(in engine: Engine) throws -> ContainerLaunch {
    guard !engine.cli.dryRun, let inheritedEntrypoint else { return self }
    var resolved = self
    resolved.baseArguments = try inheritedEntrypoint.arguments(baseArguments, in: engine)
    return resolved
  }
}
