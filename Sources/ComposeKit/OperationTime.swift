import Darwin
import Foundation

struct OperationTimeRange {
  let since: OperationTimestamp?
  let until: OperationTimestamp?

  init(options: Options, now: Date = Date()) throws {
    func bound(_ option: String) throws -> OperationTimestamp? {
      guard let value = options.value(option), !value.isEmpty else { return nil }
      guard let time = OperationTimestamp.parse(value, relativeTo: now) else {
        throw ComposeError(
          "invalid --\(option) time '\(value)'. Use a timestamp or a duration such as 15m")
      }
      return time
    }
    since = try bound("since")
    until = try bound("until")
  }

  var isEmpty: Bool {
    if let since, let until { return since > until }
    return false
  }

  func includes(_ time: OperationTimestamp) -> Bool {
    (since.map { $0 <= time } ?? true) && (until.map { $0 >= time } ?? true)
  }
}

struct OperationTimestamp: Comparable {
  private static let nanosPerSecond: Int64 = 1_000_000_000

  private let seconds: Int64
  private let nanoseconds: Int64

  private init(seconds: Int64, nanoseconds: Int64 = 0) {
    self.seconds = seconds
    self.nanoseconds = nanoseconds
  }

  init(_ date: Date) {
    let whole = floor(date.timeIntervalSinceReferenceDate)
    seconds = Int64(whole + Date.timeIntervalBetween1970AndReferenceDate)
    nanoseconds = Int64((date.timeIntervalSinceReferenceDate - whole) * 1_000_000_000)
  }

  private var wholeSecond: Date {
    Date(
      timeIntervalSinceReferenceDate: Double(seconds) - Date.timeIntervalBetween1970AndReferenceDate
    )
  }

  var date: Date {
    wholeSecond.addingTimeInterval(Double(nanoseconds) / 1_000_000_000)
  }

  func rfc3339(in zone: TimeZone) -> String {
    let text = wholeSecond.ISO8601Format(.init(timeZoneSeparator: .colon, timeZone: zone))
    guard nanoseconds != 0 else { return text }
    let digits = String(format: "%09d", Int32(nanoseconds))
    let fraction = digits.reversed().drop(while: { $0 == "0" }).reversed()
    let zoneStart = text.index(text.startIndex, offsetBy: 19)
    return "\(text[..<zoneStart]).\(String(fraction))\(text[zoneStart...])"
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.seconds, lhs.nanoseconds) < (rhs.seconds, rhs.nanoseconds)
  }

  static func parse(_ value: String, relativeTo now: Date) -> Self? {
    if value != "0", let duration = GoDuration.nanoseconds(value) {
      let reference = Self(now)
      // Docker sends relative bounds as whole Unix seconds, rounded down.
      let offset = 0 &- duration
      let fraction = reference.nanoseconds + offset % nanosPerSecond
      let carry = fraction < 0 ? -1 : fraction / nanosPerSecond
      return Self(seconds: reference.seconds + offset / nanosPerSecond + carry)
    }
    if let match = value.wholeMatch(of: #/(?<seconds>\+?[0-9]+)(?:\.(?<fraction>\+?[0-9]+))?/#),
      let seconds = Int64(match.output.seconds)
    {
      guard let fraction = match.output.fraction else { return Self(seconds: seconds) }
      guard Int64(fraction) != nil else { return nil }
      return Self(seconds: seconds, nanoseconds: decimalNanoseconds(fraction))
    }
    return calendarTimestamp(value, localOffset: TimeZone.current.secondsFromGMT(for: now))
  }

  static func calendarTimestamp(_ value: String, localOffset: Int = 0) -> Self? {
    guard
      let match = value.wholeMatch(
        of:
          #/(?<year>[0-9]{4})-(?<month>[0-9]{2})-(?<day>[0-9]{2})(?:T(?<hour>[0-9]{1,2})(?::(?<minute>[0-9]{2})(?::(?<second>[0-9]{2})(?:[.,](?<fraction>[0-9]+))?)?)?)?(?<zone>Z|(?<sign>[+-])(?<offsetHour>[0-9]{2}):(?<offsetMinute>[0-9]{2}))?/#
      ),
      let year = Int32(match.output.year),
      let month = Int32(match.output.month), (1...12).contains(month),
      let day = Int32(match.output.day), (1...31).contains(day),
      let hour = Int32(match.output.hour ?? "0"), hour < 24,
      let minute = Int32(match.output.minute ?? "0"), minute < 60,
      let second = Int32(match.output.second ?? "0"), second < 60
    else { return nil }
    let offset: Int
    if let sign = match.output.sign, let offsetHour = match.output.offsetHour.flatMap({ Int($0) }),
      let offsetMinute = match.output.offsetMinute.flatMap({ Int($0) }),
      offsetHour <= 24, offsetMinute <= 60
    {
      offset = (offsetHour * 3600 + offsetMinute * 60) * (sign == "-" ? -1 : 1)
    } else if match.output.zone == "Z" {
      offset = 0
    } else if match.output.zone == nil {
      offset = localOffset
    } else {
      return nil
    }
    var civil = tm()
    civil.tm_year = year - 1900
    civil.tm_mon = month - 1
    civil.tm_mday = day
    civil.tm_hour = hour
    civil.tm_min = minute
    civil.tm_sec = second
    let unix = timegm(&civil)
    guard civil.tm_mday == day else { return nil }
    return Self(
      seconds: Int64(unix - offset),
      nanoseconds: match.output.fraction.map(decimalNanoseconds) ?? 0)
  }

  private static func decimalNanoseconds(_ fraction: Substring) -> Int64 {
    let digits = fraction.prefix(9)
    return Int64(digits + String(repeating: "0", count: 9 - digits.count)) ?? 0
  }

}

enum GoDuration {
  private static let durationUnits: [Substring: UInt64] = [
    "h": 3_600_000_000_000, "m": 60_000_000_000, "s": 1_000_000_000, "ms": 1_000_000,
    "us": 1000, "\u{00B5}s": 1000, "\u{03BC}s": 1000, "ns": 1,
  ]

  static func nanoseconds(_ value: String) -> Int64? {
    let negative = value.first == "-"
    let signed = negative || value.first == "+"
    var remaining = signed ? value.dropFirst() : value[...]
    if remaining == "0" { return 0 }
    guard !remaining.isEmpty else { return nil }
    var total: UInt64 = 0
    let limit = UInt64(Int64.max) + (negative ? 1 : 0)
    while let match = remaining.prefixMatch(
      of: #/(?<whole>[0-9]*)(?:\.(?<fraction>[0-9]*))?(?<unit>ns|us|\u{00B5}s|\u{03BC}s|ms|s|m|h)/#)
    {
      let digits = match.output.whole
      let fraction = match.output.fraction ?? ""
      guard !digits.isEmpty || !fraction.isEmpty,
        let whole = UInt64(digits.isEmpty ? "0" : digits),
        let scale = durationUnits[match.output.unit]
      else { return nil }
      let (wholeNanos, overflow) = whole.multipliedReportingOverflow(by: scale)
      guard !overflow, wholeNanos <= limit - total else { return nil }
      total += wholeNanos
      if !fraction.isEmpty, let decimal = Double("0.\(fraction)") {
        let fractionalNanos = UInt64(decimal * Double(scale))
        guard fractionalNanos <= limit - total else { return nil }
        total += fractionalNanos
      }
      remaining = remaining[match.range.upperBound...]
    }
    guard remaining.isEmpty else { return nil }
    return Int64(bitPattern: negative ? 0 &- total : total)
  }
}
