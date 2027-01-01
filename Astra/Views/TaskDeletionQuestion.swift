import Foundation
import ASTRAModels

/// Asked before tasks are deleted. Active routines that answer in them stop
/// first.
struct TaskDeletionQuestion: Identifiable {
    let id = UUID()
    let tasks: [AgentTask]
    /// The active routines whose runs need these tasks.
    let schedules: [TaskSchedule]
    // Written down now: another window can delete the rows while this one asks.
    let title: String
    let message: String?
    let confirmLabel: String

    @MainActor
    init(tasks: [AgentTask], schedules: [TaskSchedule]) {
        self.tasks = tasks
        self.schedules = schedules
        guard !schedules.isEmpty else {
            title = "Delete \"\(tasks.first?.title ?? "task")\"?"
            message = nil
            confirmLabel = "Delete"
            return
        }
        title = "Pause linked routines before deleting?"
        let names = schedules.map(\.name).joined(separator: ", ")
        let subject = tasks.count == 1
            ? "This task is the same-thread conversation source"
            : "\(tasks.count) tasks are the same-thread conversation sources"
        message = "\(subject) for active routines: \(names). Continuing will pause those routines first so future runs do not lose their thread."
        confirmLabel = "Pause Routines and Delete"
    }
}
