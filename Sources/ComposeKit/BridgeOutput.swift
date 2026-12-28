import Darwin
import Foundation

struct BridgeOutput {
  let directory: URL
  private let original: Identity?

  private struct Identity: Equatable {
    let device: dev_t
    let inode: ino_t
    let seconds: time_t
    let nanos: Int

    static func read(_ path: String) throws -> Self? {
      var info = stat()
      guard lstat(path, &info) == 0 else {
        if errno == ENOENT { return nil }
        throw ComposeError("cannot inspect output \(path): \(String(cString: strerror(errno)))")
      }
      guard info.st_mode & S_IFMT == S_IFDIR else {
        throw ComposeError("output must be a directory, not a file or symbolic link: \(path)")
      }
      return Self(
        device: info.st_dev, inode: info.st_ino, seconds: info.st_mtimespec.tv_sec,
        nanos: info.st_mtimespec.tv_nsec)
    }
  }

  init(
    _ path: String, allowReplacement: Bool, confirm: Bool, inputs: [URL] = [],
    inputTree: URL? = nil
  ) throws {
    guard !path.isEmpty else { throw ComposeError("output directory cannot be empty") }
    directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    let target = directory.resolvingSymlinksInPath().pathComponents
    let protected =
      inputs
      + [inputTree, URL.currentDirectory(), FileManager.default.homeDirectoryForCurrentUser]
      .compactMap { $0 }
    guard
      !protected.contains(where: { Self.containsInput($0, in: target) })
    else {
      throw ComposeError(
        "refusing to replace the working directory, home directory, or a bridge input: \(path)")
    }
    original = try Identity.read(directory.path)
    guard original != nil else { return }
    if let inputTree, target.starts(with: inputTree.resolvingSymlinksInPath().pathComponents) {
      throw ComposeError("refusing to replace output inside a bridge input directory: \(path)")
    }
    guard allowReplacement else { throw ComposeError("output directory already exists: \(path)") }
    if !confirm, try !FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty {
      guard isatty(STDIN_FILENO) == 1 else {
        throw ComposeError(
          "output directory is not empty: \(path). Use --yes to replace its contents")
      }
      warn("Replace all contents of \(directory.path)? [y/N]")
      guard let answer = readLine()?.lowercased(), ["y", "yes"].contains(answer) else {
        throw ComposeError("output replacement cancelled")
      }
    }
  }

  private static func containsInput(_ input: URL, in target: [String]) -> Bool {
    let input = input.standardizedFileURL
    var pending = [input]
    var visited = Set<String>()
    while let path = pending.popLast() {
      guard visited.insert(path.path).inserted else { continue }
      let resolved = path.resolvingSymlinksInPath().pathComponents
      if path == input || resolved.count > target.count, resolved.starts(with: target) {
        return true
      }
      guard path.path != "/" else { continue }
      let parent = path.deletingLastPathComponent()
      pending.append(parent)
      if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path.path) {
        let resolvedParent = parent.resolvingSymlinksInPath()
        if resolvedParent.pathComponents.starts(with: target) { return true }
        var destination =
          link.hasPrefix("/") ? URL(fileURLWithPath: "/", isDirectory: true) : resolvedParent
        for component in link.split(separator: "/") {
          if component == ".." {
            pending.append(destination)
            destination = destination.resolvingSymlinksInPath()
            if destination.path != "/" { destination.deleteLastPathComponent() }
          } else if component != "." {
            destination.appendPathComponent(String(component))
          }
        }
        pending.append(destination)
      }
    }
    return false
  }

  func write(using cli: AppleCLI, _ produce: (AppleCLI, URL, URL) throws -> Void) throws {
    try cli.withInterruptibleCommands { cli in
      try cli.checkInterruption()
      let files = FileManager.default
      let parent = directory.deletingLastPathComponent()
      try files.createDirectory(at: parent, withIntermediateDirectories: true)
      let work = parent.appendingPathComponent(".compose-bridge-\(UUID().uuidString)")
      try files.createDirectory(
        at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer {
        do { try files.removeItem(at: work) } catch {
          warn(
            "could not remove bridge staging directory \(work.path): \(error.localizedDescription)")
        }
      }
      let result = work.appendingPathComponent("result")
      try files.createDirectory(
        at: result, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try produce(cli, work, result)
      guard try Identity.read(directory.path) == original else {
        throw ComposeError("output directory changed during conversion: \(directory.path)")
      }
      let flags = original == nil ? RENAME_EXCL : RENAME_SWAP
      try cli.checkInterruption()
      guard renamex_np(result.path, directory.path, UInt32(flags)) == 0 else {
        throw ComposeError("cannot install bridge output: \(String(cString: strerror(errno)))")
      }
    }
  }
}
