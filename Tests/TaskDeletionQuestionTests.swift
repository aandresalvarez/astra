import Testing
import ASTRAModels
@testable import ASTRA

@Suite("The question before a task is deleted")
@MainActor
struct TaskDeletionQuestionTests {
    @Test("It names the task, and the routines that answer in it")
    func words() {
        let task = AgentTask(title: "Weekly report", goal: "Example")
        let plain = TaskDeletionQuestion(tasks: [task], schedules: [])
        #expect(plain.title == "Delete \"Weekly report\"?")
        #expect(plain.message == nil)
        #expect(plain.confirmLabel == "Delete")

        let routines = ["Every Monday", "Every Friday"].map { TaskSchedule(name: $0, goal: "Example", scheduleType: .weekly) }
        let linked = TaskDeletionQuestion(tasks: [task], schedules: routines)
        #expect(linked.title != plain.title)
        #expect(linked.message?.contains("Every Monday, Every Friday") == true)
        #expect(linked.message?.hasPrefix("This task is") == true)
        #expect(linked.confirmLabel != plain.confirmLabel)

        let both = TaskDeletionQuestion(tasks: [task, AgentTask(title: "Other", goal: "Example")], schedules: routines)
        #expect(both.message?.hasPrefix("2 tasks are") == true)
    }
}
