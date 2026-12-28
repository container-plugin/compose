import Darwin
import Foundation

struct BindMountIdentity {
  let path: String
  let info: stat

  init?(_ source: String) {
    guard source.hasPrefix("/"), !source.utf8.contains(0),
      let resolved = realpath(source, nil)
    else { return nil }
    defer { free(resolved) }
    path = String(cString: resolved)
    var info = stat()
    guard lstat(path, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT)
    else { return nil }
    self.info = info
  }

  func receipt(in directory: URL, target: String) -> RuntimeFile {
    let birth = info.st_birthtimespec
    let identity = "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
    return RuntimeFile(
      location: directory.appendingPathComponent(digest("bind/" + target))
        .appendingPathExtension("bind"),
      contents: Data(digest(identity + "/" + path).utf8), mode: 0o600)
  }

  func matches(_ other: stat) -> Bool {
    info.st_dev == other.st_dev && info.st_ino == other.st_ino
      && info.st_birthtimespec.tv_sec == other.st_birthtimespec.tv_sec
      && info.st_birthtimespec.tv_nsec == other.st_birthtimespec.tv_nsec
      && info.st_mode & S_IFMT == other.st_mode & S_IFMT
  }
}

extension InheritedVolume {
  func bindReceipt(in directory: URL) -> RuntimeFile? {
    let path: String
    switch source {
    case .bind(let file, _, _): path = file
    case .image: path = ImageMount.location(in: directory, target: target).path
    default: return nil
    }
    return BindMountIdentity(path)?.receipt(in: directory, target: target)
  }
}
