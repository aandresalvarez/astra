import Foundation
import Testing
@testable import ASTRA

@Suite("What a routine says about its times")
struct RoutineWordsTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private let words = RoutineWords(calendar: Self.calendar, locale: Locale(identifier: "en_GB"))
    private let american = RoutineWords(calendar: Self.calendar, locale: Locale(identifier: "en_US"))

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test("Each kind of timing")
    func when() {
        var timing = RoutineTiming()
        #expect(words.when(timing) == "Every day at 8:00")
        timing.every = .week
        timing.hour = 21
        #expect(words.when(timing) == "Every Monday at 21:00")
        timing.every = .once
        timing.day = date(2027, 1, 1, 21)
        #expect(words.when(timing) == "On Friday, January 1 at 21:00")
        timing.day = RoutineTiming.noDay
        #expect(words.when(timing) == "Once")
    }

    @Test("The clock is the one of the Mac")
    func clock() {
        #expect(american.clock(hour: 8, minute: 0) == "8:00 AM")
        #expect(american.clock(hour: 0, minute: 5) == "12:05 AM")
        #expect(american.clock(hour: 12, minute: 0) == "12:00 PM")
        #expect(american.clock(hour: 21, minute: 30) == "9:30 PM")
        #expect(words.clock(hour: 0, minute: 5) == "0:05")
        #expect(words.clock(hour: 21, minute: 30) == "21:30")
    }

    @Test("The time between two runs", arguments: [
        (900, "Every 15 minutes", "15 minutes"), (3_600, "Every hour", "1 hour"),
        (14_400, "Every 4 hours", "4 hours"), (5_400, "Every 90 minutes", "90 minutes"),
        (60, "Every minute", "1 minute")
    ])
    func interval(seconds: Int, every: String, length: String) {
        var timing = RoutineTiming()
        timing.every = .hours
        timing.interval = seconds
        #expect(words.when(timing) == every)
        #expect(RoutineWords.interval(seconds) == length)
    }

    @Test("The next run, also in another year")
    func next() {
        let now = date(2026, 12, 31, 12)
        #expect(words.next(date(2026, 12, 31, 20), now: now) == "today at 20:00")
        #expect(words.next(date(2027, 1, 1, 8), now: now) == "tomorrow at 8:00")
        #expect(words.next(date(2027, 1, 2, 8), now: now) == "on Saturday, January 2 at 8:00")
        #expect(words.next(date(2028, 1, 3, 8), now: now) == "on Monday, January 3, 2028 at 8:00")
    }

    @Test("A run that is over")
    func past() {
        let now = date(2026, 12, 31, 12)
        #expect(words.past(date(2026, 12, 31, 8), now: now) == "Today at 8:00")
        #expect(words.past(date(2026, 12, 30, 8), now: now) == "Yesterday at 8:00")
        #expect(words.past(date(2026, 12, 27, 9, 42), now: now) == "Dec 27 at 9:42")
        #expect(words.past(date(2025, 12, 27, 9, 42), now: now) == "Dec 27, 2025 at 9:42")
    }

    @Test("The first words of the request are the name", arguments: [
        ("Check the tickets. Then write a summary.", "Check the tickets"),
        ("Check the new tickets and write a summary of them for the team.", "Check the new tickets and write a summary of"),
        ("# Report\nWrite it.", "Report"),
        ("\n - look at e.g. this file", "look at e.g. this file"),
        ("   ", "New routine")
    ])
    func name(request: String, name: String) {
        #expect(RoutineWords.name(from: request) == name)
    }
}
