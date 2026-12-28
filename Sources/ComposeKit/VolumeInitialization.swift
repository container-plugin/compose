import Foundation

struct VolumeInitialization: Sendable {
  struct Mount: Sendable {
    enum Destination: Sendable {
      case disk(String)
      case bind(VolumeDirectory)
    }

    let destination: Destination
    let target: String
  }

  let mounts: [Mount]
  let image: ImageTarget
  let allowPull: Bool

  init?(mounts: [Mount], service: String, project: Project, options: Options) throws {
    guard !mounts.isEmpty else { return nil }
    let source = try ImageService(service, project: project)
    image = try source.target.selected
    self.mounts = mounts
    allowPull = (options.value("pull") ?? source.config["pull_policy"].string) != "never"
  }

  func prepare(in engine: Engine) throws {
    var attached: Set<String>?
    let candidates = try mounts.filter { mount in
      switch mount.destination {
      case .bind(let directory): return try directory.isEmpty()
      case .disk(let name):
        if attached == nil {
          attached = try Set(
            engine.cli.inventory().filter(\.running).flatMap { LaunchResources($0).volumes.keys })
        }
        return attached?.contains(name) != true
      }
    }
    guard !candidates.isEmpty, let manifest = try engine.localManifest(image) else { return }
    try withCopyDirectory { directory in
      let rootfs = try ImageMount.archive(
        image, in: engine, directory: directory.appendingPathComponent("image"),
        expectedDigest: manifest)
      let input = directory.appendingPathComponent("input", isDirectory: true)
      try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
      for mount in candidates {
        if case .bind(let directory) = mount.destination {
          try directory.populate(from: rootfs, target: mount.target, scratch: input)
          continue
        }
        guard case .disk(let name) = mount.destination else { continue }
        let archive = input.appendingPathComponent("contents.tar")
        guard try PathCopy.writeVolumeContents(mount.target, from: rootfs, to: archive) else {
          continue
        }
        let helper = try VolumeHelper(name, in: engine, allowPull: allowPull)
        try helper.run(input: input, script: Self.populate)
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.removeItem(at: archive.appendingPathExtension("links"))
      }
    }
  }

  // Check emptiness while the helper holds the writable disk attachment. Apple formats
  // new volumes with an empty lost+found directory.
  private static let populate = #"""
    cd /output
    for item in .[!.]* ..?* *; do
      [ ! -L "$item" ] || exit 0
      [ -e "$item" ] || continue
      [ "$item" = lost+found ] && [ -d "$item" ] || exit 0
    done
    if [ -d lost+found ]; then rmdir lost+found 2>/dev/null || exit 0; fi
    stage=$(mktemp -d .compose-XXXXXXXX)
    trap 'rm -rf "$stage"' EXIT
    tar -xpf /input/contents.tar -C "$stage"
    while IFS= read -r -d '' owner && IFS= read -r -d '' path; do
      chown -h "$owner" "$stage/$path"
    done </input/contents.tar.links
    for item in "$stage"/.[!.]* "$stage"/..?* "$stage"/*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      mv "$item" .
    done
    chown "$(stat -c %u:%g "$stage")" .
    chmod "$(stat -c %a "$stage")" .
    """#
}

struct VolumeHelper {
  private static let digest =
    "sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
  private static let reference = "docker.io/library/busybox@" + digest
  private let cli: AppleCLI
  private let image: String
  let volume: String

  init(_ volume: String, in engine: Engine, allowPull: Bool) throws {
    self.volume = volume
    cli = engine.cli
    if try engine.localImage(Self.reference)?.digest == Self.digest {
      image = Self.reference
      return
    }
    let cached = try cli.json(["image", "list", "--format", "json"]).array
    for entry in cached where entry["configuration"]["descriptor"]["digest"].string == Self.digest {
      guard let reference = entry["configuration"]["name"].string,
        reference != Self.reference, !reference.hasPrefix("-"),
        try engine.localImage(reference)?.digest == Self.digest
      else { continue }
      image = reference
      return
    }
    guard allowPull else {
      throw ComposeError(
        "volume \(volume) needs the helper image. Run container image pull \(Self.reference)")
    }
    image = Self.reference
  }

  func run(
    input: URL, script: String, arguments: [String] = [],
    beforeStart: (Value) throws -> Void = { _ in }
  ) throws {
    guard !input.path.contains(":") else {
      throw ComposeError("the volume helper needs a temporary path without ':'")
    }
    let name = "compose-volume-" + UUID().uuidString.lowercased()
    _ = try cli.capture(
      [
        "create", "--name", name, "--platform", "linux/arm64", "--network", "none", "--no-dns",
        "--read-only", "--cpus", "1", "--memory", "256M",
        "--mount", "type=volume,source=\(volume),target=/output",
        "--volume", "\(input.path):/input:ro", "--entrypoint", "/bin/sh",
        image, "-ec", script, "compose-volume",
      ] + arguments)
    let remove = ["delete", "--force", "--", name]
    do {
      let created = try cli.json(["inspect", name])
      guard created.array.count == 1, let config = created.array.first?["configuration"],
        config["image"]["descriptor"]["digest"].string == Self.digest,
        config["networks"] == .array([]), config["mounts"].array.count == 2,
        let output = config["mounts"].array.first(where: { $0["destination"].string == "/output" }),
        output["type"]["volume"]["name"].string == volume, output["options"] == .array([]),
        let source = config["mounts"].array.first(where: { $0["destination"].string == "/input" }),
        source["source"].string == input.path, source["options"] == .array(["ro"])
      else { throw ComposeError("unexpected image or mounts for volume helper \(name)") }
      try beforeStart(output)
      _ = try cli.capture(["start", "--attach", "--", name])
    } catch {
      do { _ = try cli.capture(remove) } catch {
        warn("could not remove volume helper \(name): \(error)")
      }
      throw error
    }
    _ = try cli.capture(remove)
  }
}
