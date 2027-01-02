import Foundation
import ASTRAModels

/// When a routine runs, as the person sets it.
struct RoutineTiming: Equatable, Sendable {
    enum Every: String, CaseIterable, Sendable {
        case day, week, hours, once
    }

    var every = Every.day
    /// As in `Calendar`: 1 is Sunday.
    var weekday = 2
    /// The time between two runs, in seconds.
    var interval = 14_400
    var hour = 8
    var minute = 0
    /// Only for one run. Its hour and minute are the ones above.
    var day = Date()

    static let intervals = [900, 1_800, 3_600, 14_400, 43_200]

    /// The day of a single run that has none yet: a routine that came from
    /// another person runs once, but not on a day that the sender chose.
    static let noDay = Date.distantPast

    /// No run is closer to the last one than this, whatever a file says.
    private static let shortestInterval = 60

    init() {
        day = Self.dayToCome(hour: hour, minute: minute, after: Date(), calendar: .current)
    }

    init(_ routine: TaskSchedule, calendar: Calendar = .current) {
        self.init(routine, calendar: calendar, now: Date())
    }

    init(_ routine: TaskSchedule, calendar: Calendar, now: Date) {
        weekday = min(max(routine.weeklyDayOfWeek, 1), 7)
        interval = routine.intervalSeconds
        hour = min(max(routine.dailyHour, 0), 23)
        minute = min(max(routine.dailyMinute, 0), 59)
        switch routine.scheduleType {
        case .daily: every = .day
        case .weekly: every = .week
        case .interval: every = .hours
        case .once: every = .once
        }
        guard every == .once else {
            // What a person sees first when they change it to one run.
            day = Self.dayToCome(hour: hour, minute: minute, after: now, calendar: calendar)
            return
        }
        guard routine.nextFireDate < .distantFuture else {
            day = Self.noDay
            return
        }
        day = routine.nextFireDate
        hour = calendar.component(.hour, from: routine.nextFireDate)
        minute = calendar.component(.minute, from: routine.nextFireDate)
    }

    /// The first time after `date`. Nil when its only time has passed.
    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        switch every {
        case .day:
            return calendar.nextDate(after: date, matching: clock, matchingPolicy: .nextTime)
        case .week:
            var match = clock
            match.weekday = weekday
            return calendar.nextDate(after: date, matching: match, matchingPolicy: .nextTime)
        case .hours:
            return date.addingTimeInterval(TimeInterval(max(interval, Self.shortestInterval)))
        case .once:
            return onlyTime(calendar: calendar).flatMap { $0 > date ? $0 : nil }
        }
    }

    /// Puts it in the routine, with its next time. A single run keeps its time
    /// also when that has passed: it is what the routine says about itself.
    func write(to routine: TaskSchedule, now: Date, calendar: Calendar = .current) {
        routine.weeklyDayOfWeek = weekday
        routine.intervalSeconds = max(interval, Self.shortestInterval)
        routine.dailyHour = hour
        routine.dailyMinute = minute
        switch every {
        case .day: routine.scheduleType = .daily
        case .week: routine.scheduleType = .weekly
        case .hours: routine.scheduleType = .interval
        case .once: routine.scheduleType = .once
        }
        if every == .once {
            routine.nextFireDate = onlyTime(calendar: calendar) ?? .distantFuture
        } else if let next = next(after: now, calendar: calendar) {
            routine.nextFireDate = next
        }
    }

    private var clock: DateComponents { DateComponents(hour: hour, minute: minute, second: 0) }

    private func onlyTime(calendar: Calendar) -> Date? {
        guard day > Self.noDay else { return nil }
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
    }

    private static func dayToCome(hour: Int, minute: Int, after now: Date, calendar: Calendar) -> Date {
        calendar.nextDate(
            after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime
        ) ?? now
    }
}
