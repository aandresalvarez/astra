import Foundation
import SwiftData
import ASTRAModels

enum RoutineRunNowResult: Equatable {
    case started
    /// One of its runs waits or goes on.
    case alreadyRunning
    /// In an archived workspace, or it could not be saved.
    case refused(String)
}

extension TaskScheduler {
    static let runNotSaved = "ASTRA could not save the run, so it did not start."

    /// Runs the routine once, now, also one that is off. Its next time stays as
    /// it is.
    @discardableResult
    func runNow(_ routine: TaskSchedule, modelContext: ModelContext, taskQueue: TaskQueue) -> RoutineRunNowResult {
        runNow(routine, modelContext: modelContext, taskQueue: taskQueue, persist: nil)
    }

    /// `persist` lets a test make the save fail.
    @discardableResult
    func runNow(
        _ routine: TaskSchedule, modelContext: ModelContext, taskQueue: TaskQueue, persist: (() throws -> Void)?
    ) -> RoutineRunNowResult {
        guard routine.isLive else { return .refused(Self.runNotSaved) }
        if let workspace = routine.workspace {
            do {
                try WorkspaceArchiveGate.requireInUse(workspace)
            } catch {
                return .refused(error.localizedDescription)
            }
        }
        guard !hasRunInProgress(routine, in: modelContext) else { return .alreadyRunning }
        let isStarted = startRun(
            of: routine, startedBy: .person, modelContext: modelContext, taskQueue: taskQueue, persist: persist
        )
        return isStarted ? .started : .refused(Self.runNotSaved)
    }

    /// A task of the routine where a person replied works too, but its run
    /// ended before that.
    private func hasRunInProgress(_ routine: TaskSchedule, in modelContext: ModelContext) -> Bool {
        let routineID = routine.id
        let tasks = (try? modelContext.fetch(FetchDescriptor<AgentTask>(
            predicate: #Predicate<AgentTask> { $0.originScheduleID == routineID && $0.isDone == false }
        ))) ?? []
        return tasks.contains { task in
            guard task.status == .queued || task.status == .running else { return false }
            // A copy of the workspace has routines and tasks with the same IDs.
            guard task.workspace?.persistentModelID == routine.workspace?.persistentModelID else { return false }
            return task.id != routine.sourceTaskID && !RoutineThread.hasDelivered(task)
        }
    }
}
