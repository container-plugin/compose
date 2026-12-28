import Darwin
import Foundation

struct WatchCopy {
  let source: String
  let target: String
  let kind: WatchFile.Kind

  func stream(to replica: ContainerRecord, cli: AppleCLI) throws {
    let fd = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw copyPathError("cannot open watch source", source) }
    let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? input.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw ComposeError("watch source changed during synchronization: \(source)")
    }
    let mode = String(info.st_mode & 0o777, radix: 8)
    let arguments = [
      "exec", "--interactive", "--user", "0:0", replica.id,
      "sh", "-c", Self.writeFile, "watch", target, String(info.st_size), mode,
    ]
    let result = try cli.supervisedCommand(
      cli.process(arguments), args: arguments, discardOutput: true, input: input)
    let detail = String(decoding: result.diagnostics, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = result.status
    guard code == 0 else {
      throw ComposeError(
        detail.isEmpty ? "container exec exited with status \(code)" : detail, code: code)
    }
  }

  private static let writeFile = #"""
    set -eu
    cd /
    remaining=${1#/}
    parent=
    while [ "${remaining#*/}" != "$remaining" ]; do
      component=${remaining%%/*}
      part="./$component"
      parent="$parent/$component"
      remaining=${remaining#*/}
      if [ -L "$part" ]; then
        printf '%s\n' "watch refuses symbolic link $part" >&2
        exit 1
      fi
      [ -d "$part" ] || mkdir -- "$part"
      cd -P -- "$part"
      if [ "$PWD" != "$parent" ]; then
        printf '%s\n' "watch destination parent changed: $parent" >&2
        exit 1
      fi
    done
    path="./$remaining"
    staged=$(mktemp .compose-watch.XXXXXX)
    trap 'rm -f -- "$staged"' EXIT
    cat > "$staged"
    if [ "$(wc -c < "$staged" | tr -d ' ')" != "$2" ]; then
      printf '%s\n' "watch source size changed during synchronization: $1" >&2
      exit 1
    fi
    chmod "$3" "$staged"
    if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
      printf '%s\n' "watch destination is not a regular file: $1" >&2
      exit 1
    fi
    mv -fT -- "$staged" "$path"
    """#
}
