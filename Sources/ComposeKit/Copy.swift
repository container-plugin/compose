import Darwin
import Foundation

extension Engine {
  func copyPaths() throws {
    let arguments = options.arguments
    guard arguments.count == 2 else {
      throw ComposeError("usage: compose cp [OPTIONS] SOURCE DESTINATION")
    }
    let copy = PathCopy(
      engine: self, preserveOwner: operationFlag("archive"),
      followLink: operationFlag("follow-link"))
    let source = try CopyPath(arguments[0])
    let destination = try CopyPath(arguments[1])
    let index = try operationIndex()

    func candidates(for service: String) throws -> [ContainerRecord] {
      let containers = try operationRecords(
        [service], includeOneOff: index == 0 && operationFlag("all")
      ).filter { $0.matchesOperationIndex(index) }
      guard !containers.isEmpty else {
        throw ComposeError("no container found for service \"\(service)\"")
      }
      guard !containers.contains(where: \.providerRelay) else {
        throw ComposeError("service \(service) is a provider network relay")
      }
      return containers
    }

    func sourceContainer(for service: String) throws -> ContainerRecord {
      let containers = try candidates(for: service)
      guard
        let container = containers.first(where: { $0.running && !$0.oneOff })
          ?? containers.first(where: \.running)
          ?? containers.first(where: { $0.state == "stopped" })
      else {
        throw ComposeError("cannot copy from \(containers[0].id) in state \(containers[0].state)")
      }
      return container
    }

    switch (source, destination) {
    case (.remote(let service, let path), .local(let local)):
      try copy.download(path, in: sourceContainer(for: service), to: local)
    case (.local(let local), .remote(let service, let path)):
      try copy.upload(local, to: path, in: candidates(for: service))
    case (.remote(let service, let path), .stream):
      try copy.download(path, in: sourceContainer(for: service), to: nil)
    case (.stream, .remote(let service, let path)):
      try copy.upload(nil, to: path, in: candidates(for: service))
    default:
      throw ComposeError("compose cp requires one service path and one local path or tar stream")
    }
  }
}

struct GuestCopyTools {
  struct Unavailable: LocalizedError {
    let id: String
    let tool: String
    var errorDescription: String? { "copying into \(id) requires guest \(tool)" }
  }

  let command: [String]
  let busybox: String?

  static func locate(
    in container: ContainerRecord, cli: AppleCLI, destination: String, preserveOwner: Bool
  ) throws -> (tools: Self, kind: String) {
    let exec = ["exec", "--user", "0:0", container.id]
    let check = ["sh", "-c", destinationType, "compose-cp", destination]
    let required = ["tar", "mkdir", "rm"] + (preserveOwner ? ["chown"] : [])
    let missing: String
    do {
      let kind = try cli.capture(exec + check + required)
      guard let tool = required.first(where: { kind == "missing-tool:\($0)" }) else {
        return (Self(command: exec, busybox: nil), kind)
      }
      missing = tool
    } catch let error as ComposeError
      where AppleCLI.missingExecutable("sh", in: error.localizedDescription)
    {
      missing = "sh"
    }
    if let path = cli.busybox(in: container, using: exec, requiring: ["sh"] + required) {
      let tools = Self(command: exec + [path], busybox: path)
      return (tools, try cli.capture(tools.command + check))
    }
    throw Unavailable(id: container.id, tool: missing)
  }

  static let enterDirectory = #"""
    remaining=$1
    while [ -n "$remaining" ]; do
      part=${remaining%%/*}
      case "$remaining" in */*) remaining=${remaining#*/} ;; *) remaining= ;; esac
      case "$part" in ''|.) continue ;; esac
      if [ -L "./$part" ]; then
        printf 'refusing to traverse a symbolic link: %s\n' "$1" >&2
        exit 1
      fi
      cd -P -- "./$part" || exit
    done
    """#

  func validateDirectory(_ path: String, label: String, cli: AppleCLI) throws {
    do {
      _ = try cli.capture(
        command + ["sh", "-c", "cd / || exit\n" + Self.enterDirectory, "compose-cp", path])
    } catch let error as ComposeError {
      throw ComposeError(
        "invalid copy directory for \(label): \(error.localizedDescription)", code: error.code)
    }
  }

  private static let destinationType = #"""
    destination=$1
    shift
    for tool do
      if ! command -v "$tool" >/dev/null 2>&1; then printf 'missing-tool:%s' "$tool"; exit; fi
    done
    if [ -L "$destination" ]; then printf link
    elif [ -d "$destination" ]; then printf directory
    elif [ -f "$destination" ]; then printf file
    elif [ -e "$destination" ]; then printf other
    else printf missing
    fi
    """#
}

func spoolCopyInput(_ input: FileHandle, to archive: URL) throws {
  let fd = open(archive.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw copyPathError("cannot spool tar archive at", archive.path) }
  let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
    try output.write(contentsOf: chunk)
  }
  try output.close()
}

extension AppleCLI {
  func withGuestCopyArchive(
    _ archive: URL, in container: ContainerRecord, tools: GuestCopyTools,
    _ extract: (String?) throws -> Void
  ) throws {
    let name = "compose-cp-\(UUID().uuidString.lowercased())"
    let command = tools.command
    let mounts = container.raw["configuration"]["mounts"].array
    let parents = ["/tmp", "/"].filter { path in
      !mounts.contains {
        guard let target = $0["destination"].string else { return false }
        return target == "/" || target == path
      }
    }
    let parent = try capture(
      command + ["sh", "-c", Self.copyScratch, tools.busybox ?? "compose-cp-stage", name]
        + parents)
    guard !parent.isEmpty else { return try extract(nil) }
    guard parents.contains(parent) else {
      throw ComposeError("unexpected temporary copy directory in \(container.id)")
    }
    let scratch = (parent == "/" ? "" : parent) + "/" + name
    let staged = "\(scratch)/archive.tar"
    func cleanup() throws {
      let code = try status(command + ["rm", "-r", "--", scratch])
      guard code == 0 else {
        throw ComposeError(
          "could not remove temporary copy directory \(container.id):\(scratch)", code: code)
      }
    }
    do {
      _ = try capture(["cp", archive.path, "\(container.id):\(staged)"])
      try extract(staged)
    } catch {
      do { try cleanup() } catch { warn(error.localizedDescription) }
      throw error
    }
    try cleanup()
  }

  private static let copyScratch = #"""
    if [ "$0" != compose-cp-stage ]; then mkdir() { "$0" mkdir "$@"; }; fi
    name=$1
    shift
    for parent do
      if [ -L "$parent" ] || [ ! -O "$parent" ]; then continue; fi
      if [ "$parent" = /tmp ] && [ ! -k "$parent" ]; then continue; fi
      scratch="${parent%/}/$name"
      if mkdir -m 700 -- "$scratch" 2>/dev/null; then
        printf '%s' "$parent"
        exit
      fi
    done
    """#
}

func withCopyDirectory<T>(_ body: (URL) throws -> T) throws -> T {
  let temporary = FileManager.default.temporaryDirectory.path
  guard let canonical = realpath(temporary, nil) else {
    throw copyPathError("cannot resolve temporary directory", temporary)
  }
  defer { free(canonical) }
  let prefix = String(cString: canonical) + "/compose-cp.XXXXXX"
  var path = Array(prefix.utf8CString)
  let created = path.withUnsafeMutableBufferPointer { buffer in
    mkdtemp(buffer.baseAddress).map { String(cString: $0) }
  }
  guard let created else {
    throw copyPathError("cannot create temporary directory", prefix)
  }
  let directory = URL(fileURLWithPath: created, isDirectory: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  return try body(directory)
}

func copyPathError(_ operation: String, _ path: String) -> ComposeError {
  ComposeError("\(operation) \(path): \(String(cString: strerror(errno)))")
}

private enum CopyPath {
  case local(String)
  case remote(String, String)
  case stream

  init(_ argument: String) throws {
    guard !argument.isEmpty else { throw ComposeError("compose cp requires nonempty paths") }
    if argument == "-" {
      self = .stream
      return
    }
    guard !argument.hasPrefix("/"), !argument.hasPrefix("."),
      let colon = argument.firstIndex(of: ":")
    else {
      self = .local(argument.hasPrefix("-") ? "./" + argument : argument)
      return
    }
    let service = String(argument[..<colon])
    let path = String(argument[argument.index(after: colon)...])
    guard !service.isEmpty, !service.contains("/"), !path.isEmpty else {
      throw ComposeError(
        "invalid copy path: \(argument); use SERVICE:PATH or an explicit local path")
    }
    self = .remote(service, path.hasPrefix("/") ? path : "/" + path)
  }
}
