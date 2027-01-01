import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Task last activity")
struct TaskLastActivityTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    @Test("A task that ended counts from its last run, not from its last change")
    func endedTask() {
        let task = AgentTask(title: "Example", goal: "example")
        task.createdAt = date("2026-11-01T09:00:00Z")
        task.updatedAt = date("2026-12-30T09:00:00Z")
        task.status = .completed
        #expect(TaskLastActivity.date(of: task) == task.updatedAt)

        task.completedAt = date("2026-11-02T09:00:00Z")
        #expect(TaskLastActivity.date(of: task) == task.completedAt)

        task.status = .running
        #expect(TaskLastActivity.date(of: task) == task.updatedAt)
    }

    @Test("A fork is not older than itself")
    func fork() {
        let task = AgentTask(title: "Example", goal: "example")
        task.status = .completed
        task.completedAt = date("2026-11-02T09:00:00Z")
        task.createdAt = date("2026-12-20T09:00:00Z")
        #expect(TaskLastActivity.date(of: task) == task.createdAt)
    }

    @Test("Cards count calendar days", arguments: [
        ("2026-12-30T00:01:00Z", "Today"),
        ("2026-12-29T23:59:00Z", "1 day ago"),
        ("2026-12-23T12:00:00Z", "7 days ago"),
        ("2027-01-02T12:00:00Z", "Today")
    ])
    func days(day: String, label: String) {
        let now = date("2026-12-30T08:00:00Z")
        #expect(TaskLastActivity.daysLabel(for: date(day), now: now, calendar: calendar) == label)
    }

    @Test("A task folds after the seventh day")
    func fold() {
        let now = date("2026-12-30T08:00:00Z")
        #expect(!TaskLastActivity.isOlderThanAWeek(date("2026-12-23T00:00:00Z"), now: now, calendar: calendar))
        #expect(TaskLastActivity.isOlderThanAWeek(date("2026-12-22T23:59:00Z"), now: now, calendar: calendar))
    }

    @Test("Only another year shows the year")
    func listLabels() {
        let now = date("2026-12-30T18:00:00Z")
        #expect(TaskLastActivity.listLabel(for: date("2026-12-29T18:00:00Z"), now: now, calendar: calendar) == "Yesterday")
        #expect(!TaskLastActivity.listLabel(for: date("2026-12-22T18:00:00Z"), now: now, calendar: calendar).contains("26"))
        #expect(TaskLastActivity.listLabel(for: date("2025-12-22T18:00:00Z"), now: now, calendar: calendar).contains("2025"))
    }
}
