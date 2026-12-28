import Foundation
import Testing

@testable import ComposeKit

struct JobScheduleTests {
  private func minute(_ iso: String) throws -> Int {
    let instant = try #require(ISO8601DateFormatter().date(from: iso))
    return Int(instant.timeIntervalSince1970 / 60)
  }

  @Test func matchesCalendarFieldsInTheSpecifiedZone() throws {
    let schedule = try JobSchedule([
      "cron": "5,20-45/10 9-17 * JAN,MAR MON-FRI", "timezone": "Asia/Seoul",
    ])
    let monday = try minute("2026-01-05T00:20:00Z")
    #expect(schedule.matches(monday))
    #expect(schedule.matches(monday + 20))
    #expect(!schedule.matches(monday + 15))
    #expect(!schedule.matches(monday - 60))
    #expect(!schedule.matches(monday - 1440))
    #expect(!schedule.matches(try minute("2026-02-02T00:20:00Z")))
  }

  @Test func supportsSundayAndTheCrontabDayRule() throws {
    let schedule = try JobSchedule(["cron": "*/15 1 5 * 0,6", "timezone": "UTC"])
    #expect(schedule.matches(try minute("2026-01-04T01:15:00Z")))
    #expect(schedule.matches(try minute("2026-01-05T01:00:00Z")))
    #expect(!schedule.matches(try minute("2026-01-06T01:00:00Z")))
    #expect(!schedule.matches(try minute("2026-01-04T01:01:00Z")))
  }

  @Test func skipsMissingLocalTimesAndRecognizesRepeatedMinutes() throws {
    let schedule = try JobSchedule(["cron": "30 1,2 * * *", "timezone": "America/New_York"])
    let spring = try minute("2026-03-08T07:30:00Z")
    #expect(!schedule.matches(spring))
    let fall = try minute("2026-11-01T05:30:00Z")
    #expect(schedule.matches(fall))
    #expect(schedule.matches(fall + 60))
  }

  @Test func retainsTheConcurrencyPolicyOfCurrentAndMissedFires() throws {
    let daily = try JobSchedule(["cron": "0 3 * * *", "timezone": "UTC"])
    let queued = try JobSchedule([
      "cron": "0 3 * * *", "timezone": "UTC", "concurrency": "queue", "missed_fires": "skip",
    ])
    let due = try minute("2026-01-02T03:00:00Z")
    #expect(daily.fire(after: due - 1, at: due) == .forbid)
    #expect(queued.fire(after: due - 1, at: due) == .queue)
    #expect(daily.fire(after: due - 3000, at: due + 1) == .forbid)
    #expect(queued.fire(after: due - 3000, at: due + 1) == nil)
    #expect(daily.fire(after: due - 1, at: due + 1, through: due) == .forbid)
    #expect(queued.fire(after: due - 1, at: due + 1, through: due) == nil)
    #expect(queued.fire(after: due - 1, at: due, through: due - 1) == nil)
    #expect(daily.fire(after: due, at: due + 120) == nil)
    #expect(daily.fire(after: due, at: due) == nil)
  }

  @Test func rejectsInvalidExpressionsAndZonesBeforeArming() {
    for cron in [
      "bad", "0 0 0 * *", "0 25 * * *", "60 * * * *", "* * * * 8", "* * * * FRI-MON",
      "*/0 * * * *", "12, * * * *", "* * * * 2/0", "* * * * 1-2/999999999999999999999",
    ] {
      #expect(throws: ComposeError.self) { try JobSchedule(["cron": .string(cron)]) }
    }
    #expect(throws: ComposeError.self) {
      try JobSchedule(["cron": "0 3 * * *", "timezone": "No/Such_Zone"])
    }
  }
}
