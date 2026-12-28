import ContainerizationOCI
import Foundation

struct CommitMetadata {
  private let reference: String
  private let platform: ContainerizationOCI.Platform
  private let config: Object
  private let author: String?
  private let comment: String?

  init(
    options: Options, container: ContainerRecord, service: ServiceSettings?, image: String,
    cli: AppleCLI
  ) throws {
    let generatedHostname = container.labels[Label.generatedHostname] == "true"
    guard !image.contains("@") else { throw ComposeError("commit requires a writable image tag") }
    reference = try ImageTarget(image, platform: nil).qualifiedName(keepingTag: true)
    let snapshot = container.raw["configuration"]
    let process = snapshot["initProcess"]
    let guest = snapshot["platform"]
    guard let arch = guest["architecture"].string, let os = guest["os"].string,
      let executable = process["executable"].string, !executable.isEmpty
    else { throw ComposeError("incomplete process or platform information for \(container.id)") }
    platform = ContainerizationOCI.Platform(arch: arch, os: os, variant: guest["variant"].string)
    guard let digest = container.imageDigest else {
      throw ComposeError("source image for \(container.id) is unavailable")
    }
    let base = try StoredImageConfig(cli: cli).read(image: digest, platform: platform)
    author = options.value("author") ?? base["author"].string
    comment = options.value("message")
    var settings = base["config"].object
    let user = process["user"]
    if let name = user["raw"]["userString"].string {
      settings["User"] = .string(name)
    } else if let uid = user["id"]["uid"].int, let gid = user["id"]["gid"].int {
      settings["User"] = .string("\(uid):\(gid)")
    } else {
      throw ComposeError("unknown process user for \(container.id)")
    }
    let arguments = [executable] + process["arguments"].strings
    let entrypoint = service?.entrypoint ?? settings["Entrypoint"]?.strings ?? []
    let prefix = arguments.starts(with: entrypoint) ? entrypoint : [executable]
    settings["Entrypoint"] = prefix.isEmpty ? nil : .array(prefix.map(Value.string))
    settings["Cmd"] = .array(arguments.dropFirst(prefix.count).map(Value.string))
    settings["Env"] =
      generatedHostname
      ? .array(
        process["environment"].strings.filter { !$0.hasPrefix("HOSTNAME=") }.map(Value.string))
      : process["environment"]
    settings["WorkingDir"] = process["workingDirectory"]
    var labels = settings["Labels", default: [:]].object.merging(snapshot["labels"].object) {
      _, new in new
    }
    labels[Label.generatedHostname] = nil
    settings["Labels"] = .object(labels)
    if let signal = container.labels[Label.stopSignal] ?? snapshot["stopSignal"].string {
      settings["StopSignal"] = .string(signal)
    }
    let published = snapshot["publishedPorts"].array.flatMap(OperationPort.expand)
    let declared =
      container.labels[Label.exposedPorts]?.split(separator: ",").map(String.init) ?? []
    let ports = OperationPort.includingExposed(in: published, declared: declared)
    if !ports.isEmpty {
      var exposed = settings["ExposedPorts"]?.object ?? [:]
      for port in ports { exposed["\(port.target)/\(port.proto)"] = [:] }
      settings["ExposedPorts"] = .object(exposed)
    }
    if let health = service?.healthcheckConfig {
      let check = try Healthcheck.imageSettings(health, inheriting: base["config"]["Healthcheck"])
      if !check.isNull { settings["Healthcheck"] = check }
    }
    var changes = CommitChanges(settings)
    config = try changes.applying(options.values("change"))
  }

  func archive(rootfs: URL) throws -> (file: URL, digest: String) {
    let directory = rootfs.deletingLastPathComponent()
    let layout = directory.appendingPathComponent("layout")
    let blobs = layout.appendingPathComponent("blobs/sha256")
    try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    let writer = try ContentWriter(for: blobs)
    let data = try writer.create(from: rootfs)
    try FileManager.default.removeItem(at: rootfs)
    let layer = Descriptor(
      mediaType: MediaTypes.imageLayer, digest: data.digest.digestString, size: data.size)
    let date = Value.string(ISO8601DateFormatter().string(from: Date()))
    var history: Object = ["created": date, "created_by": "container compose commit"]
    history["comment"] = comment.map(Value.string)
    history["author"] = author.map(Value.string)
    var image: Object = [
      "architecture": .string(platform.architecture), "os": .string(platform.os),
      "created": date, "config": .object(config), "history": [.object(history)],
      "rootfs": ["type": "layers", "diff_ids": [.string(layer.digest)]],
    ]
    image["author"] = author.map(Value.string)
    image["variant"] = platform.variant.map(Value.string)
    let content = try writer.create(from: image)
    let config = Descriptor(
      mediaType: MediaTypes.imageConfig, digest: content.digest.digestString, size: content.size)
    let manifest = try writer.create(from: Manifest(config: config, layers: [layer]))
    let descriptor = Descriptor(
      mediaType: MediaTypes.imageManifest, digest: manifest.digest.digestString,
      size: manifest.size, platform: platform)
    let archive = try OCIImageLayout.archive(descriptor, named: reference, in: layout)
    return (archive, descriptor.digest)
  }
}
