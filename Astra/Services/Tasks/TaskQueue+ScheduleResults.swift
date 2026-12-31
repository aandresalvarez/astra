import Foundation
import SwiftData
import ASTRAModels
import ASTRAPersistence

extension TaskQueue {
    /// Route a completed schedule-spawned task's results based on the schedule's resultMode.
    @MainActor
    func routeScheduleResult(task: AgentTask, scheduleID: UUID, modelContext: ModelContext) {
        guard let schedule = Self.schedule(scheduleID, of: task, in: modelContext) else { return }

        let growing = schedule.resultMode == .sameThread ? RoutineThread.growing(of: schedule, in: modelContext) : .notYet
        if schedule.resultMode == .sameThread {
            // The task that grows is where a person replies: its later turns are
            // theirs, but for one that did the first run again. So are those of
            // any other task that delivered its answer.
            if case .found(let growingTask) = growing, growingTask.persistentModelID == task.persistentModelID {
                correctResultOfFirstRun(task, of: schedule, modelContext: modelContext)
                return
            }
            guard !RoutineThread.hasDelivered(task) else { return }
        }

        guard RuntimeTurnSettlementService.stageScheduleRouting(task: task, scheduleID: scheduleID,
            modelContext: modelContext) else { return }

        let lastRun = task.runs.sorted { $0.startedAt < $1.startedAt }.last
        let outputSummary = Self.resultSummary(of: lastRun)
        let statusStr = task.status.rawValue

        switch schedule.resultMode {
        case .sameThread:
            switch growing {
            case .found(let growingTask):
                mergeSameThreadScheduleResult(
                    from: task,
                    into: growingTask,
                    schedule: schedule,
                    latestRun: lastRun,
                    modelContext: modelContext
                )
                for artifact in task.artifacts {
                    artifact.task = growingTask
                }
                // Preserve the completed scheduled child as the hidden
                // owner of its immutable request/source/run ledger.
                // The source thread receives copied presentation data,
                // but history identity is never rewritten or deleted.
                task.isDone = true
                // The lists leave it out only when nothing in it is lost.
                if RoutineThread.isAddedWhole(task) { task.chainedFromID = growingTask.id }
            case .notYet where RoutineThread.canGrow(task):
                RoutineThread.adopt(task, for: schedule)
            case .notYet, .unclear:
                if schedule.sourceTaskID != nil {
                    modelContext.insert(TaskEvent(
                        task: task,
                        eventType: TaskEventTypes.System.info,
                        payload: "Original same-thread task was not found. This run stayed as an independent task."
                    ))
                }
            }
            schedule.appendRunResult(status: statusStr, summary: outputSummary, taskID: task.id)

        case .newTask:
            // Task already exists independently. It can still be the first run of
            // a routine that had one task for all its answers until now.
            if schedule.sourceTaskID == task.id {
                correctResultOfFirstRun(task, of: schedule, modelContext: modelContext)
            }

        case .scheduleLog:
            schedule.appendRunResult(status: statusStr, summary: outputSummary, taskID: task.id)
        }

        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: schedule.workspace, modelContext: modelContext)
    }

    /// For a turn that a person started, also when it never got a run, and for a
    /// run that they approved: the run of a routine that waited for them ends
    /// here, and not in `executeTask`. So does one that they let the agent try
    /// again.
    @MainActor
    func routeRoutineRunThatWentOn(_ task: AgentTask, modelContext: ModelContext) {
        guard task.isLive, task.isTerminal, let scheduleID = task.originScheduleID,
              let schedule = Self.schedule(scheduleID, of: task, in: modelContext) else { return }
        if schedule.sourceTaskID == task.id {
            correctResultOfFirstRun(task, of: schedule, modelContext: modelContext)
        } else if RoutineThread.isRunThatWentOn(task, in: modelContext),
                  !schedule.runResults.contains(where: { $0.taskID == task.id.uuidString }) {
            routeScheduleResult(task: task, scheduleID: scheduleID, modelContext: modelContext)
        }
    }

    /// Nil also when the workspace has two with this ID: neither gets it then.
    @MainActor
    private static func schedule(_ id: UUID, of task: AgentTask, in modelContext: ModelContext) -> TaskSchedule? {
        let owner = task.workspace?.persistentModelID
        var descriptor = FetchDescriptor<TaskSchedule>(
            predicate: #Predicate<TaskSchedule> { $0.id == id && $0.workspace?.persistentModelID == owner }
        )
        descriptor.fetchLimit = 2
        guard let schedules = try? modelContext.fetch(descriptor), schedules.count == 1 else { return nil }
        return schedules.first
    }

    /// A first run that failed is the task that grows, and a person can retry it
    /// there. What the routine kept of it follows. It keeps its date, which is
    /// its place among the runs. What was kept of a later run stays as it is.
    @MainActor
    private func correctResultOfFirstRun(_ task: AgentTask, of schedule: TaskSchedule, modelContext: ModelContext) {
        guard RoutineThread.canGrow(task),
              let run = RoutineThread.lastAttempt(of: task, in: modelContext) else { return }
        var results = schedule.runResults
        guard let index = results.firstIndex(where: { $0.taskID == task.id.uuidString }) else { return }
        let kept = results[index]
        let now = TaskSchedule.RunResult(
            date: kept.date, status: task.status.rawValue, summary: Self.resultSummary(of: run), taskID: kept.taskID
        )
        guard kept.status != now.status || kept.summary != now.summary else { return }
        results[index] = now
        schedule.runResults = results
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: schedule.workspace, modelContext: modelContext)
    }

    private static func resultSummary(of run: TaskRun?) -> String { String((run?.output ?? "No output").prefix(500)) }

    @MainActor
    func mergeSameThreadScheduleResult(
        from scheduledTask: AgentTask,
        into sourceTask: AgentTask,
        schedule: TaskSchedule,
        latestRun: TaskRun?,
        modelContext: ModelContext
    ) {
        let message = Self.sameThreadSchedulePrompt(schedule: schedule, fallbackGoal: scheduledTask.goal)
        let sourceMessage = TaskEvent(
            task: sourceTask,
            eventType: TaskEventTypes.Conversation.userMessage,
            payload: message
        )
        sourceMessage.timestamp = latestRun?.startedAt ?? Date()
        TaskEventInsertionService.insert(sourceMessage, into: modelContext)

        if let latestRun {
            let copiedRun = TaskRun(task: sourceTask)
            copiedRun.status = latestRun.status
            copiedRun.startedAt = latestRun.startedAt
            copiedRun.completedAt = latestRun.completedAt
            copiedRun.tokensUsed = latestRun.tokensUsed
            copiedRun.inputTokens = latestRun.inputTokens
            copiedRun.outputTokens = latestRun.outputTokens
            copiedRun.exitCode = latestRun.exitCode
            copiedRun.setOutput(latestRun.output)
            copiedRun.costUSD = latestRun.costUSD
            copiedRun.fileChangesJSON = latestRun.fileChangesJSON
            copiedRun.stopReason = latestRun.stopReason
            modelContext.insert(copiedRun)
            RoutineThread.recordTurn(copiedRun, message: message, in: sourceTask)

            sourceTask.tokensUsed = RuntimeUsageArithmetic.adding(sourceTask.tokensUsed, latestRun.tokensUsed)
            sourceTask.costUSD += latestRun.costUSD
            sourceTask.completedAt = latestRun.completedAt
            sourceTask.updatedAt = latestRun.completedAt ?? Date()
        } else {
            let fallbackEvent = TaskEvent(
                task: sourceTask,
                type: "schedule.result",
                payload: "**\(schedule.name)** — \(Self.dateFormatter.string(from: Date()))\nStatus: \(scheduledTask.status.rawValue)\n\nNo output was captured."
            )
            modelContext.insert(fallbackEvent)
            sourceTask.updatedAt = Date()
        }

        // A turn of a person that goes on there, or a question that waits for
        // them, says more about the task than an answer that was added to it.
        if ![.queued, .running, .pendingUser].contains(sourceTask.status) {
            TaskStateMachine.mirrorScheduleResultStatus(
                sourceTask: sourceTask,
                scheduledTask: scheduledTask,
                modelContext: modelContext,
                at: sourceTask.updatedAt
            )
        }
        sourceTask.isDone = false
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return f
    }()

    private static func sameThreadSchedulePrompt(schedule: TaskSchedule, fallbackGoal: String) -> String {
        let trimmedGoal = goalWithoutConversation(schedule).trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = trimmedGoal.isEmpty ? fallbackGoal : trimmedGoal
        return """
        Routine run: \(schedule.name)

        \(goal)
        """
    }

    /// The conversation that a routine was made from is long, and it is already
    /// in the task that grows: each run would show all of it again.
    private static func goalWithoutConversation(_ schedule: TaskSchedule) -> String {
        let goal = schedule.effectiveGoal
        guard !schedule.conversationContext.isEmpty,
              let heading = goal.range(of: "Conversation context from when this routine was created:\n", options: .backwards),
              goal[heading.upperBound...] == schedule.conversationContext else { return goal }
        return String(goal[..<heading.lowerBound])
    }
}
