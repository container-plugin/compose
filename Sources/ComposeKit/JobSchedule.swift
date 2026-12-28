import Foundation

struct JobSchedule: Sendable {
  enum Concurrency {
    case forbid, queue
  }

  private let calendar: Calendar
  private let minutes: Set<Int>
  private let hours: Set<Int>
  private let days: Set<Int>
  private let months: Set<Int>
  private let weekdays: Set<Int>
  private let eitherDay: Bool
  private let concurrency: Concurrency
  private let catchUp: Bool

  init(_ entry: Value) throws {
    var clock = Calendar(identifier: .gregorian)
    if let name = entry["timezone"].string, !name.isEmpty {
      guard let zone = TimeZone(identifier: name) else {
        throw ComposeError("unknown schedule timezone '\(name)'")
      }
      clock.timeZone = zone
    } else {
      clock.timeZone = .autoupdatingCurrent
    }
    calendar = clock
    let expression = entry["cron"].string ?? ""
    let fields = expression.uppercased().split(whereSeparator: \.isWhitespace)
    guard fields.count == 5 else {
      throw ComposeError("expected five fields in cron '\(expression)'")
    }
    minutes = try Self.values(fields[0], in: 0...59)
    hours = try Self.values(fields[1], in: 0...23)
    days = try Self.values(fields[2], in: 1...31)
    months = try Self.values(
      fields[3], in: 1...12,
      names: ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"])
    weekdays = try Set(
      Self.values(
        fields[4], in: 0...7, names: ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"]
      ).map { $0 % 7 })
    eitherDay = !fields[2].hasPrefix("*") && !fields[4].hasPrefix("*")
    concurrency = entry["concurrency"] == "queue" ? .queue : .forbid
    catchUp = entry["missed_fires"] != "skip"
  }

  private static func values(_ field: Substring, in bounds: ClosedRange<Int>, names: [String] = [])
    throws -> Set<Int>
  {
    let error = ComposeError("invalid cron field '\(field)'")
    func number(_ text: Substring) throws -> Int {
      if let index = names.firstIndex(of: String(text)) { return index + bounds.lowerBound }
      guard text.allSatisfy(\.isNumber), let value = Int(text), bounds.contains(value) else {
        throw error
      }
      return value
    }
    var values = Set<Int>()
    for part in field.split(separator: ",", omittingEmptySubsequences: false) {
      let pieces = part.split(separator: "/", omittingEmptySubsequences: false)
      guard pieces.count <= 2, let range = pieces.first else { throw error }
      let step: Int
      if pieces.count == 2 {
        guard pieces[1].allSatisfy(\.isNumber), let n = Int(pieces[1]), n > 0 else { throw error }
        step = min(n, bounds.count)
      } else {
        step = 1
      }
      let start: Int
      let end: Int
      if range == "*" {
        start = bounds.lowerBound
        end = bounds.upperBound
      } else {
        let endpoints = range.split(separator: "-", omittingEmptySubsequences: false)
        guard endpoints.count <= 2, let first = endpoints.first else { throw error }
        start = try number(first)
        end =
          try endpoints.count == 2
          ? number(endpoints[1]) : (pieces.count == 2 ? bounds.upperBound : start)
        guard start <= end else { throw error }
      }
      values.formUnion(stride(from: start, through: end, by: step))
    }
    return values
  }

  private func matchesDay(_ fields: DateComponents) -> Bool {
    guard let month = fields.month, let day = fields.day, let weekday = fields.weekday,
      months.contains(month)
    else { return false }
    let byDate = days.contains(day)
    let byWeek = weekdays.contains(weekday - 1)
    return eitherDay ? byDate || byWeek : byDate && byWeek
  }

  func matches(_ minute: Int) -> Bool {
    let date = Date(timeIntervalSince1970: Double(minute) * 60)
    let fields = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
    guard let hour = fields.hour, let minute = fields.minute else { return false }
    return hours.contains(hour) && minutes.contains(minute) && matchesDay(fields)
  }

  func fire(after previous: Int, at current: Int, through cutoff: Int? = nil) -> Concurrency? {
    let latest = min(cutoff ?? current, current)
    guard latest > previous else { return nil }
    if matches(latest), catchUp || latest == current { return concurrency }
    guard catchUp else { return nil }
    var minute = latest - 1
    while minute > previous {
      let date = Date(timeIntervalSince1970: Double(minute) * 60)
      let fields = calendar.dateComponents([.day, .month, .weekday], from: date)
      let first = Int(calendar.startOfDay(for: date).timeIntervalSince1970 / 60)
      if matchesDay(fields) {
        for candidate in stride(from: minute, through: max(first, previous + 1), by: -1) {
          if matches(candidate) { return concurrency }
        }
      }
      minute = first - 1
    }
    return nil
  }
}
