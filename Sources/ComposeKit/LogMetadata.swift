import Foundation

struct LogMetadata: Codable, Sendable {
  static let options: Set<String> = ["labels", "labels-regex", "env", "env-regex", "tag"]

  private struct Selection: Codable {
    let names: [String]
    let pattern: String?

    init(_ key: String, options: Object, field: Normalization) throws {
      let list = try options[key].map(field.at(key).scalar) ?? ""
      names = list.split(separator: ",").map(String.init)
      let filter = field.at(key + "-regex")
      let expression = try options[key + "-regex"].map(filter.scalar)
      pattern = expression.flatMap { $0.isEmpty ? nil : $0 }
      if let pattern {
        do {
          _ = try NSRegularExpression(pattern: pattern)
        } catch {
          throw filter.error("invalid regular expression")
        }
      }
    }

    func matching(_ entries: [String: String]) throws -> [String: String] {
      let keys = Set(names.map { Data($0.utf8) })
      let expression = try pattern.map { try NSRegularExpression(pattern: $0) }
      return entries.filter { name, _ in
        keys.contains(Data(name.utf8))
          || expression?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
      }
    }
  }

  private let labels: Selection
  private let environment: Selection
  private let tag: String?

  init?(_ options: Object, field: Normalization) throws {
    guard !Self.options.isDisjoint(with: options.keys) else { return nil }
    labels = try Selection("labels", options: options, field: field)
    environment = try Selection("env", options: options, field: field)
    tag = try options["tag"].map(field.at("tag").scalar)
    if let tag { _ = try TemplateProgram(tag) }
  }

  func attributes(for record: ContainerRecord) throws -> [String: String]? {
    var result = try labels.matching(record.labels)
    let process = record.raw["configuration"]["initProcess"]
    let variables = process["environment"].strings.reduce(into: [String: String]()) {
      fields, entry in
      guard let split = entry.firstIndex(of: "=") else { return }
      fields[String(entry[..<split])] = String(entry[entry.index(after: split)...])
    }
    result.merge(try environment.matching(variables)) { _, variable in variable }
    if let tag, !tag.isEmpty {
      let digest = record.imageDigest ?? ""
      let imageID = digest.split(separator: ":").last.map(String.init) ?? ""
      let command = process["executable"].strings + process["arguments"].strings
      let value = try TemplateProgram(tag).logTag([
        "Name": record.id, "ID": String(record.id.prefix(12)), "FullID": record.id,
        "ImageName": record.image, "ImageID": String(imageID.prefix(12)), "ImageFullID": digest,
        "Command": command.joined(separator: " "), "Hostname": ProcessInfo.processInfo.hostName,
        "DaemonName": "container-apiserver",
      ])
      if !value.isEmpty { result["tag"] = value }
    }
    return result.isEmpty ? nil : result
  }
}
