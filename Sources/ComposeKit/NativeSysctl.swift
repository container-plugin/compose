import ArgumentParser

struct NativeSysctl: ExpressibleByArgument {
  let key: String
  let value: String

  var assignment: String { "\(key)=\(value)" }

  init?(argument: String) {
    let fields = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    guard fields.count == 2,
      let setting = try? Self(key: String(fields[0]), value: String(fields[1]))
    else { return nil }
    self = setting
  }

  init(key: String, value raw: String?) throws(ComposeError) {
    guard let format = Self.formats[key] else {
      throw ComposeError("unsupported sysctls key \(String(reflecting: key))")
    }
    self.key = key
    switch format {
    case .integer(let range):
      guard let number = canonicalSysctlInteger(raw, in: range) else {
        throw ComposeError(
          "sysctls.\(key) must be a canonical decimal integer from \(range.lowerBound) to \(range.upperBound)"
        )
      }
      value = String(number)
    case .integers(let ranges, let ascending):
      let fields = raw?.split(whereSeparator: { $0 == " " || $0 == "\t" }) ?? []
      let values = zip(fields, ranges).compactMap { field, range in
        canonicalSysctlInteger(String(field), in: range)
      }
      guard fields.count == ranges.count, values.count == ranges.count,
        !ascending || values == values.sorted()
      else {
        let order = ascending ? " in ascending order" : ""
        throw ComposeError(
          "sysctls.\(key) must contain \(ranges.count) canonical decimal integers within range\(order)"
        )
      }
      value = values.map(String.init).joined(separator: " ")
    case .congestionControl:
      guard let raw, raw.wholeMatch(of: #/[a-zA-Z0-9_]{1,15}/#) != nil else {
        throw ComposeError("sysctls.\(key) must be a TCP congestion control algorithm name")
      }
      value = raw
    }
  }

  static func validate(_ settings: [Self]) throws(ComposeError) {
    let values = Dictionary(
      settings.map { ($0.key, $0.value) }, uniquingKeysWith: { _, value in value })
    // Linux also sets the default when it applies either of these all-interface settings.
    for control in ["disable_ipv6", "forwarding"] {
      let all = "net.ipv6.conf.all.\(control)"
      let defaults = "net.ipv6.conf.default.\(control)"
      if let allValue = values[all], let defaultValue = values[defaults], allValue != defaultValue {
        throw ComposeError("sysctls.\(all) and sysctls.\(defaults) must use the same value")
      }
    }
  }

  private enum Format: Sendable {
    case integer(ClosedRange<UInt64>)
    case integers([ClosedRange<UInt64>], ascending: Bool = false)
    case congestionControl
  }

  private static let nonnegativeInt: ClosedRange<UInt64> = 0...UInt64(Int32.max)
  private static let ipcIDs: ClosedRange<UInt64> = 0...32768
  private static let tcpReceiveBytes: ClosedRange<UInt64> = 4096...UInt64(Int32.max)
  private static let tcpSendBytes: ClosedRange<UInt64> = 1...UInt64(Int32.max)

  private static let formats: [String: Format] = [
    "fs.mqueue.msg_default": .integer(1...65536),
    "fs.mqueue.msg_max": .integer(1...65536),
    "fs.mqueue.msgsize_default": .integer(128...(16 * 1024 * 1024)),
    "fs.mqueue.msgsize_max": .integer(128...(16 * 1024 * 1024)),
    "fs.mqueue.queues_max": .integer(nonnegativeInt),
    "kernel.msgmax": .integer(nonnegativeInt),
    "kernel.msgmnb": .integer(nonnegativeInt),
    "kernel.msgmni": .integer(ipcIDs),
    "kernel.sem": .integers([nonnegativeInt, nonnegativeInt, nonnegativeInt, ipcIDs]),
    "kernel.shm_rmid_forced": .integer(0...1),
    "kernel.shmall": .integer(0...UInt64.max),
    "kernel.shmmax": .integer(0...UInt64.max),
    "kernel.shmmni": .integer(ipcIDs),
    "net.core.optmem_max": .integer(nonnegativeInt),
    "net.core.tstamp_allow_data": .integer(0...1),
    "net.core.txrehash": .integer(0...1),
    "net.ipv4.ip_nonlocal_bind": .integer(0...1),
    "net.ipv4.tcp_congestion_control": .congestionControl,
    "net.ipv4.tcp_rmem": .integers(
      [tcpReceiveBytes, tcpReceiveBytes, tcpReceiveBytes], ascending: true),
    "net.ipv4.tcp_wmem": .integers([tcpSendBytes, tcpSendBytes, tcpSendBytes], ascending: true),
    "net.ipv6.bindv6only": .integer(0...1),
    "net.ipv6.conf.all.accept_dad": .integer(0...2),
    "net.ipv6.conf.all.disable_ipv6": .integer(0...1),
    "net.ipv6.conf.all.forwarding": .integer(0...1),
    "net.ipv6.conf.default.accept_dad": .integer(0...2),
    "net.ipv6.conf.default.accept_ra": .integer(0...2),
    "net.ipv6.conf.default.accept_redirects": .integer(0...1),
    "net.ipv6.conf.default.autoconf": .integer(0...1),
    "net.ipv6.conf.default.disable_ipv6": .integer(0...1),
    "net.ipv6.conf.default.forwarding": .integer(0...1),
    "net.ipv6.conf.default.hop_limit": .integer(1...255),
    "net.ipv6.ip_nonlocal_bind": .integer(0...1),
  ]
}

func canonicalSysctlInteger<Integer: FixedWidthInteger>(
  _ raw: String?, in range: ClosedRange<Integer>
) -> Integer? {
  guard let raw, let value = Integer(raw), range.contains(value), String(value) == raw else {
    return nil
  }
  return value
}
