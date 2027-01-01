import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

/// A change of the times on the page of a routine, step by step.
@Suite("Changed times of a routine")
@MainActor
struct RoutineTimingEditTests {
    private let calendar = Calendar.current

    /// A day in March 2030 at `hour`.
    private func date(_ day: Int, _ hour: Int) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: 2030, month: 3, day: day, hour: hour)))
    }

    private func once(_ day: Int, _ hour: Int) throws -> RoutineTiming {
        var timing = RoutineTiming()
        timing.every = .once
        timing.day = try date(day, 0)
        timing.hour = hour
        return timing
    }

    @Test("A time that has passed waits, and is saved as soon as it is to come")
    func steps() throws {
        var edit = RoutineTimingEdit()
        let saved = try once(9, 8)
        let now = try date(5, 12)
        // Today, and its time of 8:00 is over.
        let today = try once(5, 8)
        #expect(edit.take(today, saved: saved, now: now) == nil)
        #expect(edit.waiting == today)
        let stillOver = today.changed(toHour: 11, minute: 30, now: now)
        #expect(edit.take(stillOver, saved: saved, now: now) == nil)
        #expect(edit.waiting == stillOver)
        let toCome = stillOver.changed(toHour: 15, minute: 0, now: now)
        #expect(edit.take(toCome, saved: saved, now: now) == toCome)
        #expect(edit.waiting == nil)
    }

    @Test("Another rhythm, or the saved time again, ends the wait")
    func endOfTheWait() throws {
        let now = try date(5, 12)
        let saved = try once(9, 8), over = try once(5, 8)
        var edit = RoutineTimingEdit()
        #expect(edit.take(over, saved: saved, now: now) == nil)
        #expect(edit.take(saved, saved: saved, now: now) == nil)
        #expect(edit.waiting == nil)

        #expect(edit.take(over, saved: saved, now: now) == nil)
        let daily = over.changed(to: .day, now: now)
        #expect(edit.take(daily, saved: saved, now: now) == daily)
        #expect(edit.waiting == nil)
    }

    @Test("\"Once\" in place of \"Every day\" follows the same rule")
    func dailyToOnce() throws {
        let now = try date(5, 12)
        let daily = RoutineTiming()
        var edit = RoutineTimingEdit()
        // It starts tomorrow, so nothing waits.
        let first = daily.changed(to: .once, now: now)
        #expect(edit.take(first, saved: daily, now: now) == first)
        #expect(edit.waiting == nil)
        var over = first
        over.day = now
        #expect(edit.take(over, saved: daily, now: now) == nil)
        #expect(edit.waiting == over)
    }

    @Test("A routine that ran its only time opens without a question about it")
    func overBefore() throws {
        let now = try date(5, 12)
        let saved = try once(1, 8)
        var edit = RoutineTimingEdit()
        #expect(edit.waiting == nil)
        // A field that sends its value again asks nothing either.
        #expect(edit.take(saved, saved: saved, now: now) == nil)
        #expect(edit.waiting == nil)
        #expect(edit.take(saved.changed(toHour: 9, minute: 0, now: now), saved: saved, now: now) == nil)
        #expect(edit.waiting != nil)
    }

    @Test("No step turns the routine off, and the last one is saved")
    func routineStaysOn() throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check")
        let editor = RoutineEditor(modelContext: fixture.context, persist: { _, context, _ in try context.save() })
        let now = try date(5, 12)
        var edit = RoutineTimingEdit()
        func change(_ timing: RoutineTiming) throws {
            guard let timing = edit.take(timing, saved: RoutineTiming(routine), now: now) else { return }
            try editor.setTiming(timing, of: routine, now: now)
        }
        try change(try once(9, 8))
        #expect(routine.nextFireDate == (try date(9, 8)))

        try change(try once(5, 8))
        #expect(routine.isEnabled)
        #expect(routine.nextFireDate == (try date(9, 8)))

        try change(try #require(edit.waiting).changed(toHour: 15, minute: 0, now: now))
        #expect(routine.isEnabled)
        #expect(routine.nextFireDate == (try date(5, 15)))
    }

    @Test("A single run without a day has the day that its picker shows")
    func noDay() throws {
        let now = try date(5, 12)
        var timing = try once(1, 8)
        #expect(timing.shownDay(now: now) == timing.day)
        timing.day = RoutineTiming.noDay
        #expect(timing.shownDay(now: now) == now)
        #expect(timing.hasPassed(now: now))
        let changed = timing.changed(toHour: 15, minute: 0, now: now)
        #expect(changed.next(after: now) == (try date(5, 15)))
    }
}
