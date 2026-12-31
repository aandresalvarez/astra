import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The verdicts here are the ones that the app writes, because they are what
/// told such a run from one that ended at once.
@Suite("A run of a routine that waited for a person", .serialized)
@MainActor
struct RoutineWaitingRunTests {
    private let start = Date().addingTimeInterval(-86_400)

    private func hour(_ number: Int) -> Date { start.addingTimeInterval(TimeInterval(number * 3_600)) }

    /// How the first turn left the task for a person.
    enum Wait: CaseIterable, Sendable {
        case permission, permissionBeforeTheStart
    }

    private func wait(_ wait: Wait, _ task: AgentTask, in fixture: RoutineFixture, at date: Date) throws {
        let run = try fixture.turn(
            of: task, endsIn: .pendingUser, .failed, stopReason: .permissionApprovalRequired, answer: "May I read it?",
            at: date, isSettled: wait == .permission
        )
        let verdict = RuntimeTurnSettlementService.verdict(for: run, task: task)
        #expect((verdict == nil) == (wait == .permissionBeforeTheStart))
        #expect(verdict?.scheduleID == nil)
    }

    private func approve(_ task: AgentTask, in fixture: RoutineFixture) throws {
        try fixture.check(ExecutionRequestSubmissionService.submitPermissionResume(
            message: "Go on", executionPolicy: .default, for: task, into: fixture.context
        ))
    }

    private func relaunch(_ fixture: RoutineFixture) async {
        await RuntimeTurnSettlementRecoveryService.resume(
            modelContext: fixture.context, taskQueue: fixture.queue, autoExport: false
        )
    }

    @Test("Its answer is delivered when the turn after the wait ends, once", arguments: Wait.allCases)
    func firstRun(wait: Wait) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = try fixture.startedRun(of: routine, at: hour(1))
        try self.wait(wait, task, in: fixture, at: hour(1))
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        #expect(routine.sourceTaskID == nil)

        try approve(task, in: fixture)
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        #expect(routine.sourceTaskID == nil)
        try fixture.turn(of: task, endsIn: .completed, answer: "The report", at: hour(2))
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        #expect(routine.sourceTaskID == task.id)
        #expect(routine.runResults.map(\.summary) == ["The report"])
        #expect(!task.isDone)

        await relaunch(fixture)
        #expect(routine.runResults.count == 1)
        // What a person says there later is a conversation.
        try fixture.check(ExecutionRequestSubmissionService.submitFollowUp(message: "Why?", for: task, into: fixture.context))
        try fixture.turn(of: task, endsIn: .completed, answer: "Because", at: hour(3))
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        await relaunch(fixture)
        #expect(routine.runResults.map(\.summary) == ["The report"])
        await fixture.finish()
    }

    @Test("The next start of the app delivers it when ASTRA was closed before that, and only then")
    func closedBeforeDelivery() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .scheduleLog)
        let task = try fixture.startedRun(of: routine, at: hour(1))
        try wait(.permission, task, in: fixture, at: hour(1))
        await relaunch(fixture)
        #expect(routine.runResults.isEmpty)
        try approve(task, in: fixture)
        try fixture.turn(of: task, endsIn: .completed, answer: "The report", at: hour(2))
        for _ in 0..<2 { await relaunch(fixture) }
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        #expect(routine.runResults.map(\.summary) == ["The report"])
        await fixture.finish()
    }

    @Test("A later run that waited is added to the task that grows, and its own task stays in the lists", arguments: Wait.allCases)
    func laterRun(wait: Wait) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        fixture.deliver(first, of: routine)
        let second = try fixture.startedRun(of: routine, at: hour(2))
        try self.wait(wait, second, in: fixture, at: hour(2))
        #expect(first.runs.count == 1)
        try approve(second, in: fixture)
        try fixture.turn(of: second, endsIn: .completed, answer: "Two", at: hour(3))
        fixture.queue.routeRoutineRunThatWentOn(second, modelContext: fixture.context)

        #expect(first.runs.sorted { $0.startedAt < $1.startedAt }.map(\.output) == ["One", "Two"])
        #expect(second.isDone)
        #expect(second.chainedFromID == nil)
        fixture.queue.routeRoutineRunThatWentOn(second, modelContext: fixture.context)
        await relaunch(fixture)
        #expect(first.runs.count == 2)
        #expect(routine.runResults.map(\.summary) == ["One", "Two"])
        await fixture.finish()
    }

    @Test("A message that a person sends while the run works does not lose its answer")
    func messageMeanwhile() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = try fixture.startedRun(of: routine, at: hour(1))
        try fixture.check(ExecutionRequestSubmissionService.submitFollowUp(
            message: "Add the totals", for: task, into: fixture.context, at: hour(1).addingTimeInterval(60)
        ))
        try fixture.turn(of: task, endsIn: .completed, answer: "The report", at: hour(1))
        // As the queue does when the first turn ends.
        fixture.deliver(task, of: routine)
        #expect(routine.runResults.isEmpty)
        try fixture.turn(of: task, endsIn: .completed, answer: "The report with totals", at: hour(2))
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        #expect(routine.sourceTaskID == task.id)
        #expect(routine.runResults.map(\.summary) == ["The report with totals"])
        await fixture.finish()
    }

    /// How the message of a person ended without a turn of its own.
    enum Unstarted: CaseIterable, Sendable {
        case takenBackDuringTheRun, takenBack, couldNotStart
        /// "Stop queue" ends all of them at once. The next start of the app delivers.
        case endedWithTheQueue
    }

    @Test("A message that never starts does not keep the answer back", arguments: Unstarted.allCases)
    func messageWithoutATurn(end: Unstarted) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = try fixture.startedRun(of: routine, at: hour(1))
        guard case .success(let message) = ExecutionRequestSubmissionService.submitFollowUp(
            message: "Add the totals", for: task, into: fixture.context, at: hour(1).addingTimeInterval(60)
        ) else { throw RoutineFixture.NotSaved.request }
        let request = try #require(try TaskTurnRequestRepository.request(id: message.requestID, in: fixture.context))
        if end == .takenBackDuringTheRun {
            fixture.queue.cancelTurnRequest(id: request.id, workspace: fixture.workspace, modelContext: fixture.context)
            #expect(routine.runResults.isEmpty)
        }
        let run = try fixture.turn(of: task, endsIn: .completed, answer: "The report", at: hour(1))
        #expect(RuntimeTurnSettlementService.verdict(for: run, task: task)?.scheduleID == nil)
        fixture.deliver(task, of: routine)
        #expect(routine.runResults.isEmpty == (end != .takenBackDuringTheRun))

        switch end {
        case .takenBackDuringTheRun:
            break
        case .takenBack:
            fixture.queue.cancelTurnRequest(id: request.id, workspace: fixture.workspace, modelContext: fixture.context)
        case .couldNotStart:
            fixture.queue.failPersistedTurn(request, reason: "task_folder_create_failed", modelContext: fixture.context)
        case .endedWithTheQueue:
            _ = TaskTurnRequestStateMachine.transition(request, to: .cancelled)
            await relaunch(fixture)
        }
        #expect(request.state.isTerminal)
        #expect(routine.sourceTaskID == task.id)
        #expect(routine.runResults.map(\.summary) == ["The report"])
        await relaunch(fixture)
        #expect(routine.runResults.count == 1)
        await fixture.finish()
    }

    @Test("A run that a person approves without a new turn is delivered")
    func approvedInReview() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = fixture.run(of: routine, answer: "One", at: hour(1))
        fixture.deliver(first, of: routine)
        let second = try fixture.startedRun(of: routine, at: hour(2))
        // A goal that asks for a file could only be dismissed without one.
        second.goal = "Say how many tickets are open"
        try fixture.turn(of: second, endsIn: .pendingUser, answer: "Two", at: hour(2))
        fixture.queue.routeRoutineRunThatWentOn(second, modelContext: fixture.context)
        #expect(first.runs.count == 1)

        let coordinator = TaskLifecycleCoordinator(modelContext: fixture.context, taskQueue: fixture.queue)
        #expect(coordinator.approveTask(second) == nil)
        #expect(second.status == .completed)
        #expect(first.runs.count == 2)
        #expect(second.isDone)
        // One turn and no message: nothing in it is missing in the other task.
        #expect(second.chainedFromID == first.id)
        coordinator.approveTask(second)
        await relaunch(fixture)
        #expect(routine.runResults.map(\.summary) == ["One", "Two"])
        await fixture.finish()
    }

    /// ASTRA can be closed before the reply ends the usual way.
    @Test("A task from before there were marks is not delivered when a person writes in it", arguments: [false, true])
    func beforeThereWereMarks(afterRelaunch: Bool) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .scheduleLog)
        let task = try fixture.startedRun(of: routine, at: hour(1))
        try fixture.turn(of: task, endsIn: .completed, answer: "One", at: hour(1), isSettled: false)
        try fixture.check(ExecutionRequestSubmissionService.submitFollowUp(message: "Why?", for: task, into: fixture.context))
        let reply = try fixture.turn(of: task, endsIn: .completed, answer: "Because", at: hour(2))
        #expect(RuntimeTurnSettlementService.verdict(for: reply, task: task)?.scheduleID == routine.id)
        if afterRelaunch {
            await relaunch(fixture)
        } else {
            fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        }
        #expect(routine.runResults.isEmpty)
        await fixture.finish()
    }

    // MARK: - The first run again

    private func failedFirstRun(_ fixture: RoutineFixture, of routine: TaskSchedule) throws -> AgentTask {
        let task = try fixture.startedRun(of: routine, at: hour(1))
        try fixture.turn(of: task, endsIn: .failed, .failed, at: hour(1))
        fixture.deliver(task, of: routine)
        #expect(routine.sourceTaskID == task.id)
        #expect(routine.runResults.map(\.status) == ["failed"])
        return task
    }

    private func shown(_ routine: TaskSchedule, in fixture: RoutineFixture) -> [RoutineRun.State] {
        var reader = RoutineRunsReader(context: fixture.context)
        return reader.runs(of: routine, limit: 4).map(\.state)
    }

    /// A retry starts the run anew, or goes on with it.
    @Test("After a retry of the first run, the routine says how that ended, also when its later answers go elsewhere",
          arguments: [false, true], [false, true])
    func retry(goesOn: Bool, answersGoElsewhere: Bool) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = try failedFirstRun(fixture, of: routine)
        #expect(shown(routine, in: fixture) == [.failed])
        let date = try #require(routine.runResults.first?.date)
        if answersGoElsewhere { routine.resultMode = .newTask }

        try fixture.check(ExecutionRequestSubmissionService.submitRetry(
            message: goesOn ? "Continue" : nil, continuation: goesOn, for: task, into: fixture.context
        ))
        try fixture.turn(of: task, endsIn: .completed, answer: "The report", at: hour(2))
        if goesOn {
            fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        } else {
            fixture.deliver(task, of: routine)
        }
        #expect(routine.runResults.map(\.status) == ["completed"])
        #expect(routine.runResults.map(\.summary) == ["The report"])
        #expect(routine.runResults.first?.date == date)
        #expect(shown(routine, in: fixture) == [.finished])
        await fixture.finish()
    }

    @Test("A reply in the task that grows, and a retry of that reply, do not change what the routine says of its run")
    func replyIsNotARetry() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = try failedFirstRun(fixture, of: routine)
        try fixture.check(ExecutionRequestSubmissionService.submitFollowUp(message: "What went wrong?", for: task, into: fixture.context))
        try fixture.turn(of: task, endsIn: .completed, answer: "The site was down", at: hour(2))
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        try fixture.check(ExecutionRequestSubmissionService.submitRetry(
            message: "What went wrong?", continuation: true, for: task, into: fixture.context
        ))
        try fixture.turn(of: task, endsIn: .completed, answer: "The site was down", at: hour(3))
        fixture.queue.routeRoutineRunThatWentOn(task, modelContext: fixture.context)
        #expect(routine.runResults.map(\.status) == ["failed"])
        await fixture.finish()
    }

    @Test("A retry after a later answer was added does not change what the routine says of any run", arguments: [false, true])
    func retryAfterALaterAnswer(firstWorked: Bool) async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let first = try fixture.startedRun(of: routine, at: hour(1))
        try fixture.turn(
            of: first, endsIn: firstWorked ? .completed : .failed, firstWorked ? .completed : .failed, answer: "One", at: hour(1)
        )
        fixture.deliver(first, of: routine)
        let second = try fixture.startedRun(of: routine, at: hour(2))
        try fixture.turn(of: second, endsIn: .failed, .failed, answer: "Two", at: hour(2))
        fixture.deliver(second, of: routine)
        #expect(first.runs.count == 2)
        #expect(first.status == .failed)

        try fixture.check(ExecutionRequestSubmissionService.submitRetry(
            message: nil, continuation: false, for: first, into: fixture.context
        ))
        try fixture.turn(of: first, endsIn: .completed, answer: "Three", at: hour(3))
        #expect(RoutineThread.lastAttempt(of: first, in: fixture.context) == nil)
        fixture.deliver(first, of: routine)
        #expect(routine.runResults.map(\.status) == [firstWorked ? "completed" : "failed", "failed"])
        #expect(routine.runResults.map(\.summary) == ["One", "Two"])
        await fixture.finish()
    }

    @Test("A retry that a person stops leaves what the routine said")
    func stoppedRetry() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let task = try failedFirstRun(fixture, of: routine)
        try fixture.check(ExecutionRequestSubmissionService.submitRetry(
            message: nil, continuation: false, for: task, into: fixture.context
        ))
        try fixture.turn(of: task, endsIn: .cancelled, .cancelled, at: hour(2))
        fixture.deliver(task, of: routine)
        #expect(routine.runResults.map(\.status) == ["failed"])
        await fixture.finish()
    }
}

/// An answer that is added while the task that grows waits for a permission.
@Suite("A permission in the task of a routine", .serialized)
@MainActor
struct RoutinePermissionTests {
    typealias Fixture = PermissionApprovalContinuationTests.Fixture

    private let question = Date().addingTimeInterval(-7_200)

    /// The task of the fixture waits for a permission, and a routine adds its
    /// answers there. The turn that waits started an hour ago.
    private func waiting(_ fixture: Fixture) throws -> TaskSchedule {
        let binding = try fixture.blockedRequest()
        fixture.task.events.first { $0.id == binding.sourceEventID }?.timestamp = question
        let routine = TaskSchedule(name: "Ticket check", goal: "Check the tickets", workspace: fixture.task.workspace)
        routine.resultMode = .sameThread
        routine.sourceTaskID = fixture.task.id
        fixture.context.insert(routine)
        try fixture.context.save()
        return routine
    }

    @discardableResult
    private func addAnswer(of routine: TaskSchedule, startedAt date: Date, in fixture: Fixture) -> AgentTask {
        let task = AgentTask(title: "Ticket check", goal: "Check the tickets", workspace: fixture.task.workspace)
        fixture.context.insert(task)
        task.originScheduleID = routine.id
        task.status = .completed
        let run = TaskRun(task: task)
        fixture.context.insert(run)
        run.status = .completed
        run.startedAt = date
        run.completedAt = date.addingTimeInterval(5)
        run.setOutput("No new tickets")
        TaskQueue(poolSize: 1).routeScheduleResult(task: task, scheduleID: routine.id, modelContext: fixture.context)
        #expect(task.isDone)
        return task
    }

    /// What the app does with interrupted work when it starts. Returns how many
    /// turns it started again by itself.
    @discardableResult
    private func relaunch(_ fixture: Fixture) -> Int {
        TaskRunLifecycleService.recoverOrphanedRunningRuns(modelContext: fixture.context, autoExportWorkspaces: false)
        TaskTurnRequestRecoveryService.recoverInterruptedRequests(modelContext: fixture.context, autoExportWorkspaces: false)
        return LivePermissionApprovalRecovery.recover(modelContext: fixture.context, autoExportWorkspaces: false)
    }

    private func stop(_ fixture: Fixture) throws {
        TaskRunLifecycleService.cancelTask(fixture.task, modelContext: fixture.context, source: .userAction)
        try fixture.context.save()
    }

    /// The turn goes on, and a person allowed what it asked while it worked.
    /// Nothing says that the agent got that answer.
    private func allowedWhileItWorks(_ fixture: Fixture) throws -> (routine: TaskSchedule, run: TaskRun) {
        let routine = try waiting(fixture)
        let run = try #require(fixture.task.runs.first)
        TaskRuntimePermissionOpenRequestStore.closeAllOpenRequests(for: fixture.task)
        LivePermissionApprovalRecovery.record(
            binding: TaskPermissionContinuation.capture(task: fixture.task, run: run, modelContext: fixture.context, mode: .live),
            requestID: "live", runtime: fixture.task.resolvedRuntimeID, grants: [.credential(label: fixture.label)],
            taskScope: false, task: fixture.task, modelContext: fixture.context
        )
        run.status = .running
        run.completedAt = nil
        run.typedStopReason = nil
        fixture.task.status = .running
        fixture.task.completedAt = nil
        try fixture.context.save()
        return (routine, run)
    }

    private func continuations(_ fixture: Fixture) -> [TaskEvent] {
        fixture.task.events.filter { $0.type == TaskEventTypes.ExecutionRequest.permissionResume.rawValue }
    }

    private func approve(_ fixture: Fixture) -> Bool {
        if case .queued = PermissionApprovalResolutionService.approve(
            task: fixture.task, scope: .once, modelContext: fixture.context
        ) { return true }
        return false
    }

    /// The run of the answer started after the turn that waits, or before it
    /// and after the message that it answers.
    @Test("It can still be approved after an answer was added, also when ASTRA was closed in between",
          arguments: [60.0, -5_400.0], [false, true])
    func staysCurrent(started: TimeInterval, relaunches: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let routine = try waiting(fixture)
        if relaunches { #expect(relaunch(fixture) == 0) }
        addAnswer(of: routine, startedAt: Date().addingTimeInterval(started), in: fixture)
        if relaunches { #expect(relaunch(fixture) == 0) }
        #expect(fixture.task.runs.count == 2)
        #expect(fixture.task.status == .pendingUser)
        #expect(approve(fixture))
        #expect(fixture.task.events.filter { $0.type == TaskEventTypes.ExecutionRequest.permissionResume.rawValue }.count == 1)
    }

    @Test("It can still be approved after several answers of two routines were added")
    func severalAnswers() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let routine = try waiting(fixture)
        let other = TaskSchedule(name: "Mail check", goal: "Check the mail", workspace: fixture.task.workspace)
        other.resultMode = .sameThread
        other.sourceTaskID = fixture.task.id
        fixture.context.insert(other)
        for (minute, source) in [routine, other, routine].enumerated() {
            addAnswer(of: source, startedAt: Date().addingTimeInterval(Double(minute + 1) * 60), in: fixture)
        }
        let requests = try TaskTurnRequestRepository.requests(for: fixture.task, in: fixture.context)
        let added = RoutineThread.addedRuns(
            among: fixture.task.runs, in: fixture.task, requests: requests, modelContext: fixture.context
        )
        #expect(fixture.task.runs.count == 4)
        #expect(added.count == 3)
        #expect(approve(fixture))
    }

    @Test("A question of a turn that a person stopped cannot be approved after an answer was added")
    func stoppedQuestion() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let routine = try waiting(fixture)
        try stop(fixture)
        addAnswer(of: routine, startedAt: Date().addingTimeInterval(60), in: fixture)
        // The answer gave the task its own status.
        #expect(fixture.task.status == .completed)
        #expect(TaskRuntimePermissionOpenRequestStore.hasOpenRequest(for: fixture.task))
        #expect(!approve(fixture))
        #expect(fixture.task.events.contains { $0.payload.contains("no longer current") })
        #expect(continuations(fixture).isEmpty)
    }

    @Test("A turn that a person stopped does not start again by itself after an answer was added")
    func stoppedTurn() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (routine, _) = try allowedWhileItWorks(fixture)
        try stop(fixture)
        addAnswer(of: routine, startedAt: Date().addingTimeInterval(60), in: fixture)
        #expect(fixture.task.status == .completed)
        #expect(relaunch(fixture) == 0)
        #expect(continuations(fixture).isEmpty)
    }

    @Test("Nor does one that ended while its task was closed")
    func closedTask() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (routine, run) = try allowedWhileItWorks(fixture)
        fixture.task.isDone = true
        run.status = .completed
        run.completedAt = Date()
        fixture.task.status = .completed
        let runtime = fixture.task.resolvedRuntimeID
        #expect(RuntimeTurnSettlementService.commit(checkpoint: .init(
            requestID: nil, result: .init(exitCode: 0), runtime: runtime, phase: .run,
            executionPath: fixture.root.path, launchSnapshot: .init(task: fixture.task), permissionPolicy: .autonomous,
            sandboxEnforcement: .off, verifierRuntime: .init(runtime: runtime, claudePath: "/bin/sh"),
            timeoutSeconds: 10, budgetEnforcementMode: BudgetEnforcementMode.warning.rawValue,
            effectiveTokenBudget: Int.max, tokensUsed: 0, agentReportedError: false, cancelled: false,
            failureDiagnostic: nil, approvedPlan: nil, chainedGoal: "", scheduleID: nil
        ), task: fixture.task, run: run, modelContext: fixture.context, autoExport: false))
        #expect(continuations(fixture).isEmpty)
        // The next answer opens the task again.
        addAnswer(of: routine, startedAt: Date().addingTimeInterval(60), in: fixture)
        #expect(!fixture.task.isDone)
        #expect(relaunch(fixture) == 0)
        #expect(continuations(fixture).isEmpty)
    }

    @Test("A turn that was cut off when ASTRA closed goes on with what was allowed, once, also after an answer was added")
    func cutOffTurn() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let (routine, _) = try allowedWhileItWorks(fixture)
        addAnswer(of: routine, startedAt: Date().addingTimeInterval(60), in: fixture)
        #expect(fixture.task.status == .running)
        #expect(relaunch(fixture) == 1)
        #expect(relaunch(fixture) == 0)
        #expect(continuations(fixture).count == 1)
    }

    /// "Allow once" is for the request, not for one start of the agent.
    @Test("The second permission of a turn keeps the first one, also when an answer was added in between")
    func secondPermission() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let routine = try waiting(fixture)
        guard case .queued(let resumed) = PermissionApprovalResolutionService.approve(
            task: fixture.task, scope: .once, modelContext: fixture.context
        ) else { Issue.record("The first permission did not go on"); return }
        let request = try #require(try TaskTurnRequestRepository.request(id: resumed.requestID, in: fixture.context))
        let run = TaskRun(task: fixture.task)
        fixture.context.insert(run)
        run.status = .failed
        run.completedAt = Date()
        run.typedStopReason = .permissionApprovalRequired
        _ = TaskTurnRequestStateMachine.transition(request, to: .failed, runID: run.id)
        fixture.task.status = .pendingUser
        let connectorID = UUID()
        let label = "connector:\(connectorID.uuidString):API_TOKEN"
        let second = PermissionGrant.credential(label: label)
        let question = try #require(PermissionBroker.approvalPayload(
            providerID: fixture.task.resolvedRuntimeID,
            request: .connectorCredentials(connectorID: connectorID, displayName: "Records", labels: [label]),
            reason: "The connector call was blocked pending approval.", grants: [second], requestID: "second"
        ).encodedString())
        TaskRuntimePermissionOpenRequestStore.recordOpenRequest(payload: TaskPermissionContinuation.attach(
            question, continuation: TaskPermissionContinuation.capture(task: fixture.task, run: run, modelContext: fixture.context)
        ), task: fixture.task)
        try fixture.context.save()
        addAnswer(of: routine, startedAt: Date().addingTimeInterval(60), in: fixture)

        let queue = TaskQueue(poolSize: 1)
        TaskLifecycleCoordinator(modelContext: fixture.context, taskQueue: queue).approveTask(fixture.task)
        // Before anything can start.
        let isStopped = await queue.cancelAllAndWait()
        #expect(isStopped)
        let sources = continuations(fixture).compactMap(ExecutionRequestSubmissionService.decodeSourcePayload)
        #expect(sources.count == 2)
        let grants = sources.map { Set($0.executionPolicyOverride?.permissionGrants ?? []) }
        #expect(grants.contains([.credential(label: fixture.label)]))
        #expect(grants.contains([.credential(label: fixture.label), second]))
    }

    @Test("Something newer that is not such an answer still makes it old, also after an answer was added", arguments: [
        "a message in the queue", "a message without a request", "a run", "a run that nothing explains"
    ])
    func becomesOld(newer: String) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let routine = try waiting(fixture)
        let source = addAnswer(of: routine, startedAt: Date().addingTimeInterval(60), in: fixture)
        switch newer {
        case "a message in the queue":
            _ = ExecutionRequestSubmissionService.submitFollowUp(message: "Stop, do this", for: fixture.task, into: fixture.context)
        case "a message without a request":
            let message = TaskEvent(task: fixture.task, eventType: TaskEventTypes.Conversation.userMessage, payload: "Stop")
            message.timestamp = Date().addingTimeInterval(30)
            fixture.context.insert(message)
        case "a run":
            fixture.context.insert(TaskRun(task: fixture.task))
        default:
            // No task of the routine has a run of that moment any more.
            for run in source.runs { run.startedAt = run.startedAt.addingTimeInterval(1) }
            try fixture.context.save()
        }
        #expect(!approve(fixture))
        #expect(!fixture.task.events.contains { $0.type == TaskEventTypes.ExecutionRequest.permissionResume.rawValue })
    }

    /// The whole way, with a local stand-in for the agent: the first turn stops
    /// for a permission, and the queue ends the run in the turn after it.
    @Test("The queue delivers the answer of a run that stopped for a permission")
    func throughTheQueue() async throws {
        let fixture = try Fixture(runtime: .claudeCode)
        defer { fixture.cleanup() }
        let routine = TaskSchedule(name: "Ticket check", goal: "Check the tickets", workspace: fixture.task.workspace)
        routine.resultMode = .sameThread
        fixture.context.insert(routine)
        fixture.task.originScheduleID = routine.id
        let runner = CredentialBlockedRunner(connectorID: fixture.connectorID)
        let queue = TaskQueue(poolSize: 1, workerFactory: {
            let worker = AgentRuntimeWorker(processRunner: runner, providerSettingsSnapshotProvider: { .headlessScenario })
            worker.runtimeReadinessService = RuntimeReadinessService(runner: InstantSuccessBinaryRunner())
            return worker
        }, sandboxEnforcementProvider: { .off })
        defer { queue.cancelAll() }
        queue.applySettings(claudePath: "/bin/sh", defaultRuntimeID: .claudeCode,
            timeoutSeconds: 10, validationModel: "claude-sonnet-4-6", defaultPolicyLevelRaw: AgentPolicyLevel.review.rawValue)
        _ = TaskStateMachine.enqueueFromUITestSeed(fixture.task, modelContext: fixture.context)
        guard case .success(let submission) = ExecutionRequestSubmissionService.submitScheduled(
            scheduleID: routine.id, for: fixture.task, into: fixture.context
        ) else { Issue.record("The run was not saved"); return }
        await queue.signalExecutionRequest(id: submission.requestID, task: fixture.task, modelContext: fixture.context).value
        #expect(fixture.task.status == .pendingUser)
        #expect(routine.runResults.isEmpty)
        #expect(routine.sourceTaskID == nil)

        let coordinator = TaskLifecycleCoordinator(modelContext: fixture.context, taskQueue: queue)
        await coordinator.approveSimilarRuntimePermissionForTask(fixture.task)?.value
        #expect(fixture.task.status == .completed)
        #expect(routine.sourceTaskID == fixture.task.id)
        #expect(routine.runResults.map(\.status) == ["completed"])
        #expect(routine.runResults.first?.summary == "You have two open tickets.")
    }
}
