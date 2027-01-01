import Foundation
import ASTRAModels

/// When something last happened in a task, and how the lists say it.
enum TaskLastActivity {
    /// The end of the last run of a task that has ended.
    ///
    /// Not `updatedAt`: a rename, a new model and some services move it too, so
    /// a task that nobody touched for a month would look new. A task that has
    /// not ended has no such date, and there `updatedAt` is close enough.
    static func date(of task: AgentTask) -> Date {
        guard task.isTerminal, let ended = task.completedAt else { return task.updatedAt }
        // A fork starts with the end date of its source.
        return max(ended, task.createdAt)
    }

    /// Finished tasks stay on the board for this many days.
    static let recentDays = 7

    static func isOlderThanAWeek(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        days(since: date, now: now, calendar: calendar) > recentDays
    }

    /// Calendar days: a run that ended last night was one day ago this morning.
    static func days(since date: Date, now: Date = Date(), calendar: Calendar = .current) -> Int {
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
        ).day ?? 0
        return max(0, days)
    }

    /// For a card: "Today", "1 day ago", "12 days ago".
    static func daysLabel(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch days(since: date, now: now, calendar: calendar) {
        case 0: "Today"
        case 1: "1 day ago"
        case let days: "\(days) days ago"
        }
    }

    /// For a row of a list: the time today, then "Yesterday", then the day.
    static func listLabel(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch days(since: date, now: now, calendar: calendar) {
        case 0:
            return date.formatted(date: .omitted, time: .shortened)
        case 1:
            return "Yesterday"
        default:
            let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
            let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
            return date.formatted(isThisYear ? day : day.year())
        }
    }
}
