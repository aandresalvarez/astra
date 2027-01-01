import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// One workspace in memory, with settings of its own, for the tests of routines.
@MainActor
final class RoutineFixture {
    let container: ModelContainer
    let context: ModelContext
    let workspace: Workspace
    let defaults: UserDefaults = InMemoryDefaults()
    let queue = TaskQueue(poolSize: 1)
    let root: URL

    /// The folder of the workspace is only made when a test asks for it.
    init(hasFolder: Bool = false) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-routines-\(UUID().uuidString)", isDirectory: true)
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = container.mainContext
        workspace = Workspace(name: "Study", primaryPath: root.path)
        if hasFolder { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        context.insert(workspace)
        try context.save()
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Before the fixture goes: the queue and the export work on after a call.
    func finish() async {
        await queue.cancelAllAndWait()
        await WorkspacePersistenceCoordinator.waitForPendingExport(workspaceID: workspace.id)
    }

    @discardableResult
    func routine(
        _ name: String = "Daily report", goal: String = "Write the report.",
        _ type: ScheduleType = .daily, next: Date = Date().addingTimeInterval(3_600),
        answers: ScheduleResultMode = .sameThread
    ) -> TaskSchedule {
        let routine = TaskSchedule(name: name, goal: goal, workspace: workspace, scheduleType: type, nextFireDate: next)
        routine.resultMode = answers
        context.insert(routine)
        return routine
    }

    @discardableResult
    func task(_ title: String, _ status: TaskStatus = .completed) -> AgentTask {
        let task = AgentTask(title: title, goal: title, workspace: workspace)
        context.insert(task)
        task.status = status
        return task
    }

    /// The task of a run, as it is when the run ends and before its answer goes
    /// anywhere.
    @discardableResult
    func run(
        of routine: TaskSchedule, _ status: TaskStatus = .completed, _ runStatus: RunStatus = .completed,
        answer: String = "", stopReason: TaskRunStopReason? = nil, at date: Date = Date()
    ) -> AgentTask {
        let task = task(RoutineThread.title(for: routine, at: date, in: context), status)
        task.originScheduleID = routine.id
        task.createdAt = date
        add(answer, runStatus, stopReason: stopReason, to: task, at: date)
        return task
    }

    @discardableResult
    func add(
        _ answer: String, _ status: RunStatus = .completed, stopReason: TaskRunStopReason? = nil,
        to task: AgentTask, at date: Date
    ) -> TaskRun {
        let run = TaskRun(task: task)
        context.insert(run)
        run.status = status
        run.startedAt = date
        run.completedAt = status == .running ? nil : date.addingTimeInterval(1)
        run.typedStopReason = stopReason
        run.setOutput(answer)
        return run
    }

    enum NotSaved: Error { case request }

    /// The task of a run as the scheduler makes it, with the request that is
    /// still to be done.
    func startedRun(of routine: TaskSchedule, at date: Date = Date()) throws -> AgentTask {
        let task = task(RoutineThread.title(for: routine, at: date, in: context), .queued)
        task.originScheduleID = routine.id
        task.createdAt = date
        try check(ExecutionRequestSubmissionService.submitScheduled(scheduleID: routine.id, for: task, into: context, at: date))
        return task
    }

    func check(_ submission: Result<ExecutionRequestSubmissionService.Submission, ExecutionRequestSubmissionService.SubmissionError>) throws {
        guard case .success = submission else { throw NotSaved.request }
    }

    /// The next request of a task from its start to its end, with the verdict
    /// that the app writes. `isSettled` is false for a turn that stopped before
    /// the agent started: it has no verdict.
    @discardableResult
    func turn(
        of task: AgentTask, endsIn status: TaskStatus, _ runStatus: RunStatus = .completed,
        stopReason: TaskRunStopReason? = nil, answer: String = "", at date: Date, isSettled: Bool = true
    ) throws -> TaskRun {
        guard let request = try TaskTurnRequestRepository.activeRequests(for: task, in: context).first else {
            throw NotSaved.request
        }
        let run = add(answer, runStatus, stopReason: stopReason, to: task, at: date)
        _ = TaskTurnRequestStateMachine.transition(request, to: .admitted)
        _ = TaskTurnRequestStateMachine.transition(request, to: .running, runID: run.id)
        task.status = status
        guard isSettled else {
            _ = TaskTurnRequestStateMachine.transition(request, to: .failed)
            return run
        }
        let runtime = task.resolvedRuntimeID
        let checkpoint = RuntimeTurnSettlementService.Checkpoint(
            requestID: request.id, result: .init(exitCode: 0), runtime: runtime, phase: .run,
            executionPath: root.path, launchSnapshot: .init(task: task), permissionPolicy: .autonomous,
            sandboxEnforcement: .off, verifierRuntime: .init(runtime: runtime, claudePath: "/bin/sh"),
            timeoutSeconds: 10, budgetEnforcementMode: BudgetEnforcementMode.warning.rawValue,
            effectiveTokenBudget: Int.max, tokensUsed: 0, agentReportedError: false, cancelled: false,
            failureDiagnostic: nil, approvedPlan: nil, chainedGoal: "", scheduleID: task.originScheduleID
        )
        guard RuntimeTurnSettlementService.commit(
            checkpoint: checkpoint, task: task, run: run, modelContext: context, autoExport: false
        ) else { throw NotSaved.request }
        return run
    }

    /// What the queue does with the answer of a run that ended.
    func deliver(_ task: AgentTask, of routine: TaskSchedule) {
        queue.routeScheduleResult(task: task, scheduleID: routine.id, modelContext: context)
    }

    /// The mark of an answer that went where it goes.
    func markDelivered(_ task: AgentTask, of routine: TaskSchedule) {
        context.insert(TaskEvent(
            task: task, eventType: TaskEventTypes.System.runtimeScheduleResultRouted,
            payload: routine.id.uuidString, run: task.runs.first
        ))
    }

    func tasks() throws -> [AgentTask] {
        try context.fetch(FetchDescriptor<AgentTask>(sortBy: [SortDescriptor(\.createdAt)]))
    }
}
