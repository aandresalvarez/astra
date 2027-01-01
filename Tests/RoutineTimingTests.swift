import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("When a routine runs")
struct RoutineTimingTests {
    /// The clock goes forward on March 14, 2027 at 2:00, and back on November 7.
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        Self.calendar.date(from: DateComponents(year: 2027, month: month, day: day, hour: hour, minute: minute))!
    }

    private func timing(_ every: RoutineTiming.Every, _ hour: Int = 8, _ minute: Int = 0) -> RoutineTiming {
        var timing = RoutineTiming()
        timing.every = every
        timing.hour = hour
        timing.minute = minute
        return timing
    }

    @Test("Every day: today when the time is to come, else tomorrow")
    func day() {
        let timing = timing(.day)
        #expect(timing.next(after: date(1, 4, 7, 59), calendar: Self.calendar) == date(1, 4, 8))
        #expect(timing.next(after: date(1, 4, 8), calendar: Self.calendar) == date(1, 5, 8))
        #expect(timing.next(after: date(1, 31, 20), calendar: Self.calendar) == date(2, 1, 8))
    }

    @Test("Every week, on each day", arguments: [(1, 10), (2, 11), (3, 5), (4, 6), (5, 7), (6, 8), (7, 9)])
    func week(weekday: Int, day: Int) {
        var timing = timing(.week)
        timing.weekday = weekday
        // January 4, 2027 is a Monday, and its time has just passed.
        #expect(timing.next(after: date(1, 4, 8), calendar: Self.calendar) == date(1, day, 8))
    }

    @Test("A time that the clock leaves out is the next one there is, and only on that day")
    func clockGoesForward() {
        let timing = timing(.day, 2, 30)
        #expect(timing.next(after: date(3, 13, 12), calendar: Self.calendar) == date(3, 14, 3))
        #expect(timing.next(after: date(3, 14, 12), calendar: Self.calendar) == date(3, 15, 2, 30))
    }

    @Test("A time that comes twice runs once")
    func clockGoesBack() throws {
        let timing = timing(.day, 1, 30)
        let first = try #require(timing.next(after: date(11, 6, 12), calendar: Self.calendar))
        #expect(first == date(11, 7, 1, 30))
        #expect(timing.next(after: first, calendar: Self.calendar) == date(11, 8, 1, 30))
    }

    @Test("The time between two runs is kept as it is, but never less than a minute")
    func hours() {
        var timing = timing(.hours)
        timing.interval = 5_400
        #expect(timing.next(after: date(1, 4, 8), calendar: Self.calendar) == date(1, 4, 9, 30))
        timing.interval = 5
        #expect(timing.next(after: date(1, 4, 8), calendar: Self.calendar) == date(1, 4, 8, 1))
    }

    @Test("Once has one time, and none after it")
    func once() {
        var timing = timing(.once)
        timing.day = date(1, 8, 23)
        #expect(timing.next(after: date(1, 4, 8), calendar: Self.calendar) == date(1, 8, 8))
        #expect(timing.next(after: date(1, 8, 8), calendar: Self.calendar) == nil)
        timing.day = RoutineTiming.noDay
        #expect(timing.next(after: date(1, 4, 8), calendar: Self.calendar) == nil)
    }

    @Test("A routine gives back what was written in it", arguments: RoutineTiming.Every.allCases)
    @MainActor
    func roundTrip(every: RoutineTiming.Every) {
        let now = date(1, 4, 12)
        var timing = timing(every, 9, 15)
        timing.weekday = 6
        timing.interval = 5_400
        timing.day = date(1, 8, 9, 15)
        let routine = TaskSchedule(name: "Routine")
        timing.write(to: routine, now: now, calendar: Self.calendar)

        let read = RoutineTiming(routine, calendar: Self.calendar, now: now)
        #expect(read.every == every)
        #expect(read.weekday == 6)
        #expect(read.interval == 5_400)
        #expect(read.hour == 9 && read.minute == 15)
        #expect(routine.nextFireDate == timing.next(after: now, calendar: Self.calendar))
        #expect(read.next(after: now, calendar: Self.calendar) == routine.nextFireDate)
    }

    @Test("A single run without a day has none until a person chooses it")
    @MainActor
    func noDay() {
        let now = date(1, 4, 12)
        let routine = TaskSchedule(name: "Shared", scheduleType: .once, nextFireDate: .distantFuture)
        let timing = RoutineTiming(routine, calendar: Self.calendar, now: now)
        #expect(timing.day == RoutineTiming.noDay)
        timing.write(to: routine, now: now, calendar: Self.calendar)
        #expect(routine.nextFireDate == .distantFuture)
    }

    @Test("A routine that repeats offers its next day for a single run")
    @MainActor
    func dayToStartFrom() {
        let routine = TaskSchedule(name: "Routine", scheduleType: .daily)
        routine.dailyHour = 9
        routine.dailyMinute = 0
        var timing = RoutineTiming(routine, calendar: Self.calendar, now: date(1, 4, 12))
        timing.every = .once
        #expect(timing.next(after: date(1, 4, 12), calendar: Self.calendar) == date(1, 5, 9))
    }
}
