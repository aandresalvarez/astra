import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

@Observable @MainActor
final class TaskScheduler {
    private(set) var isRunning = false
    private var checkTask: Task<Void, Never>?

    /// Worst-case re-evaluation interval. Bounds staleness for schedule edits
    /// that don't notify the scheduler — identical to the previous fixed 30s
    /// poll, so there is no idle regression — while letting the loop wake
    /// sooner to fire an imminent schedule on time instead of up to 30s late.
    private static let maxSleepSeconds: TimeInterval = 30
    /// Floor to avoid a hot loop when a schedule is already due or microseconds away.
    private static let minSleepSeconds: TimeInterval = 0.5

    /// Where a run reads the agent of new tasks (`RoutineRunAgent`).
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Start the scheduler loop. Call once on app launch.
    @MainActor
    func start(modelContext: ModelContext, taskQueue: TaskQueue) {
        guard !isRunning else { return }
        isRunning = true
        AppLogger.audit(.schedulerStarted, category: "Scheduler")

        checkTask = Task { @MainActor in
            // One that is stopped before its first pass must not read the store:
            // it can be closed by then. The marking does not suspend, so nothing
            // can stop it halfway.
            if !Task.isCancelled { RoutineThread.markRunsMergedBefore(in: modelContext, defaults: defaults) }
            while !Task.isCancelled {
                // One fetch per tick, shared by firing and the sleep
                // computation, so the loop doesn't hit SwiftData twice on the
                // main actor each wake.
                let schedules = fetchEnabledSchedules(modelContext)
                let now = Date()
                fireDueSchedules(schedules, now: now, modelContext: modelContext, taskQueue: taskQueue)
                // fireSchedule advances nextFireDate in place, so the same
                // array already reflects post-fire times here.
                let wait = sleepSeconds(from: schedules, now: now)
                do {
                    try await Task.sleep(for: .seconds(wait))
                } catch { break }
            }
            isRunning = false
        }
    }

    private func fetchEnabledSchedules(_ modelContext: ModelContext) -> [TaskSchedule] {
        let descriptor = FetchDescriptor<TaskSchedule>(
            predicate: #Predicate<TaskSchedule> { $0.isEnabled == true }
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    private func fireDueSchedules(
        _ schedules: [TaskSchedule],
        now: Date,
        modelContext: ModelContext,
        taskQueue: TaskQueue
    ) {
        // In an archived workspace a routine keeps its date and does not run;
        // `restoreWorkspace` moves it on to its next time.
        for schedule in schedules where schedule.nextFireDate <= now && schedule.workspace?.isArchived != true {
            fireSchedule(schedule, modelContext: modelContext, taskQueue: taskQueue)
        }
    }

    /// Seconds to sleep before the next evaluation: until the soonest future
    /// fire time in `schedules`, clamped to [minSleep, maxSleep]. Falls back to
    /// maxSleep when nothing upcoming is scheduled. Fires imminent schedules on
    /// time without ever polling less often than the old 30s loop.
    private func sleepSeconds(from schedules: [TaskSchedule], now: Date) -> TimeInterval {
        guard let soonest = schedules.map(\.nextFireDate).filter({ $0 > now }).min() else {
            return Self.maxSleepSeconds
        }
        return min(max(soonest.timeIntervalSince(now), Self.minSleepSeconds), Self.maxSleepSeconds)
    }

    /// Convenience wrapper for callers/tests that just want the next sleep
    /// interval; the run loop uses the shared-fetch path above instead.
    @MainActor
    func nextSleepSeconds(modelContext: ModelContext) -> TimeInterval {
        sleepSeconds(from: fetchEnabledSchedules(modelContext), now: Date())
    }

    @MainActor
    func stop() {
        checkTask?.cancel()
        checkTask = nil
        // Publish the stopped state synchronously with cancellation.  The
        // loop's defer repeats this assignment when it observes cancellation,
        // but callers such as application shutdown must not observe a stale
        // running flag while awaiting the next scheduler tick.
        isRunning = false
        AppLogger.audit(.schedulerStopped, category: "Scheduler")
    }

    @MainActor
    func checkAndFire(modelContext: ModelContext, taskQueue: TaskQueue) {
        fireDueSchedules(
            fetchEnabledSchedules(modelContext),
            now: Date(),
            modelContext: modelContext,
            taskQueue: taskQueue
        )
    }

    /// The run that the clock starts. It moves the routine to its next time.
    @MainActor
    func fireSchedule(_ schedule: TaskSchedule, modelContext: ModelContext, taskQueue: TaskQueue) {
        startRun(of: schedule, startedBy: .clock, modelContext: modelContext, taskQueue: taskQueue)
    }

    enum RunStart: String {
        case clock
        /// "Run now": the next time of the routine stays as it is.
        case person
    }

    /// The one way to make and submit the task of a run. False when it could
    /// not be saved: the routine is then as it was, and there is no task.
    @MainActor
    @discardableResult
    func startRun(
        of schedule: TaskSchedule,
        startedBy start: RunStart,
        modelContext: ModelContext,
        taskQueue: TaskQueue,
        persist: (() throws -> Void)? = nil
    ) -> Bool {
        let task = makeTask(for: schedule, modelContext: modelContext)
        let before = (
            lastFiredAt: schedule.lastFiredAt, fireCount: schedule.fireCount, nextFireDate: schedule.nextFireDate,
            isEnabled: schedule.isEnabled, updatedAt: schedule.updatedAt
        )
        guard case .success(let submission) = ExecutionRequestSubmissionService.submitScheduled(
            scheduleID: schedule.id,
            for: task,
            into: modelContext,
            persist: persist,
            prepare: {
                let now = Date()
                schedule.lastFiredAt = now
                schedule.fireCount += 1
                switch start {
                case .clock: schedule.advanceNextFireDate()
                case .person: schedule.updatedAt = now
                }
            },
            rollback: {
                schedule.lastFiredAt = before.lastFiredAt
                schedule.fireCount = before.fireCount
                schedule.nextFireDate = before.nextFireDate
                schedule.isEnabled = before.isEnabled
                schedule.updatedAt = before.updatedAt
            }
        ) else {
            if !TaskEventOwnership.delete(task, in: modelContext) {
                TaskStateMachine.failUnsubmittedTask(task, modelContext: modelContext)
            }
            AppLogger.audit(.taskFailed, category: "Scheduler", taskID: task.id, fields: [
                "operation": "scheduled_execution_submission",
                "schedule_id": schedule.id.uuidString,
                "started_by": start.rawValue
            ], level: .error)
            return false
        }

        AppLogger.audit(.scheduleFired, category: "Scheduler", taskID: task.id, fields: [
            "schedule_id": schedule.id.uuidString,
            "workspace_id": schedule.workspace?.id.uuidString ?? "none",
            "started_by": start.rawValue
        ])

        taskQueue.signalExecutionRequest(
            id: submission.requestID,
            task: task,
            modelContext: modelContext
        )
        return true
    }

    @MainActor
    private func makeTask(for schedule: TaskSchedule, modelContext: ModelContext) -> AgentTask {
        let agent = RoutineRunAgent(for: schedule, defaults: defaults)
        let task = AgentTask(
            title: RoutineThread.title(for: schedule, at: Date(), in: modelContext),
            goal: schedule.templateText ?? schedule.effectiveGoal,
            workspace: schedule.workspace,
            tokenBudget: schedule.tokenBudget,
            model: agent.model,
            runtime: agent.runtime
        )
        task.reasoningEffort = agent.reasoningEffort

        for path in schedule.routinePaths where !task.inputs.contains(path) {
            task.inputs.append(path)
        }

        TaskStateMachine.enqueueFromScheduler(task, modelContext: modelContext)
        task.originScheduleID = schedule.id
        modelContext.insert(task)

        if let workspace = schedule.workspace {
            let globalDescriptor = FetchDescriptor<Skill>(predicate: #Predicate { $0.isGlobal == true })
            let globals = (try? modelContext.fetch(globalDescriptor)) ?? []
            // An older routine without a choice never had skills, and keeps it so.
            let skills = schedule.agent == .asInNewTasks && !Self.namesSkills(schedule)
                ? Self.skillsOfNewTask(text: task.goal, inputs: task.inputs, in: workspace, globalSkills: globals)
                : Self.resolvedSkills(for: schedule, globalSkills: globals)
            for skill in AgentTask.storableSkills(skills, in: task.workspace) {
                task.skills.append(skill)
            }
        }
        return task
    }

    // MARK: - What a run can use

    /// Whether the routine, or its template, says which skills it uses.
    private static func namesSkills(_ schedule: TaskSchedule) -> Bool {
        if !schedule.skillIDs.isEmpty { return true }
        guard let templateID = schedule.templateID else { return false }
        return schedule.workspace?.templates.first { $0.id == templateID }?.defaultSkillIDs.isEmpty == false
    }

    /// What the composer attaches to a new task with this text: the skills of
    /// the workspace that the text asks for. The ones of a plugin reach a run
    /// by themselves, but one that a person wrote for the workspace does not.
    static func skillsOfNewTask(
        text: String, inputs: [String], in workspace: Workspace, globalSkills: [Skill]
    ) -> [Skill] {
        ComposerTaskProjection.scopedSkills(
            WorkspaceCapabilities(workspace: workspace, globalSkills: globalSkills).composerSkills,
            forTaskText: text, inputs: inputs, workspace: workspace
        )
    }

    static func resolvedSkills(for schedule: TaskSchedule, globalSkills: [Skill]) -> [Skill] {
        guard let workspace = schedule.workspace else { return [] }

        let effectiveSkillIDs: [String]
        if !schedule.skillIDs.isEmpty {
            effectiveSkillIDs = schedule.skillIDs
        } else if let templateID = schedule.templateID,
                  let template = workspace.templates.first(where: { $0.id == templateID }),
                  !template.defaultSkillIDs.isEmpty {
            effectiveSkillIDs = template.defaultSkillIDs
        } else {
            effectiveSkillIDs = []
        }

        guard !effectiveSkillIDs.isEmpty else { return [] }

        let idSet = Set(effectiveSkillIDs)
        return WorkspaceCapabilities.routineSkills(in: workspace, globalSkills: globalSkills)
            .filter { idSet.contains($0.id.uuidString) }
    }
}
