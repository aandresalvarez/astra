import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Retry of a plan whose required check could not run ends in that check. The
/// queue has no workers here, so the test stands for the agent's run.
@Suite("Retry of a plan that could not be checked", .serialized)
@MainActor
struct RetryUncheckedPlanTests {
    private typealias Fixture = PermissionApprovalContinuationTests.Fixture
    private let turns = RuntimeTurnSettlementTests()

    private nonisolated static let plan = TaskPlanPayload(
        title: "Proof", goal: "Prove it", steps: [.init(id: "verify", title: "Verify", status: .done)],
        validationContract: .init(assertions: [
            .init(id: "tests", description: "Tests pass", method: .command, command: "make test")
        ])
    )

    private func settle(_ fixture: Fixture, run: TaskRun, request: TaskTurnRequest) async throws {
        let captured = turns.checkpoint(fixture, request: request, plan: .init(plan: Self.plan, step: nil))
        try RuntimeTurnSettlementService.capture(captured, task: fixture.task, run: run, modelContext: fixture.context)
        #expect(await RuntimeTurnSettlementService.settle(
            checkpoint: captured, task: fixture.task, run: run, modelContext: fixture.context, autoExport: false
        ))
    }

    /// A finished plan run whose check could not run: what its run recorded
    /// about its container cannot be read.
    /// With `testCommand`, the task's own test command comes before the plan's
    /// checks and is what could not run.
    private func uncheckedPlan(testCommand: Bool = false, _ plan: TaskPlanPayload = Self.plan) async throws -> Fixture {
        let fixture = try Fixture(disk: true)
        if testCommand {
            fixture.task.validationStrategy = .runTests
            fixture.task.testCommand = "make test"
        }
        try "test:\n\t@true\n".write(to: fixture.root.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        try "Done".write(to: fixture.root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        TaskPlanService.recordCreated(plan, task: fixture.task, modelContext: fixture.context)
        let (run, request) = try turns.runningTurn(fixture, plan: .init(plan: plan, step: nil))
        run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"#
        try await settle(fixture, run: run, request: request)
        #expect(run.typedStopReason == ValidationService.notCheckedStopReason)
        #expect(request.state == .failed && fixture.task.status == .pendingUser)
        return fixture
    }

    private func retry(_ fixture: Fixture, queue: TaskQueue) throws -> (TaskTurnRequest, TaskExecutionSourcePayloadV1) {
        #expect(TaskLifecycleCoordinator(modelContext: fixture.context, taskQueue: queue).retryTask(fixture.task) != nil)
        let request = try #require(try TaskTurnRequestRepository.requests(for: fixture.task, in: fixture.context).last)
        let event = try #require(fixture.task.events.first { $0.id == request.sourceEventID })
        return (request, try #require(ExecutionRequestSubmissionService.decodeSourcePayload(event)))
    }

    /// The queue goes on reading the store after a request is sent. It ends
    /// before the files are removed, also when the test throws.
    private func withQueue(_ fixture: Fixture, _ body: (Fixture, TaskQueue) async throws -> Void) async throws {
        let queue = TaskQueue(poolSize: 0)
        var failure: (any Error)?
        do { try await body(fixture, queue) } catch { failure = error }
        #expect(await queue.cancelAllAndWait())
        await fixture.cleanup().value
        if let failure { throw failure }
    }

    private func passedChecks(_ task: AgentTask) -> Int {
        task.events.filter { $0.type == TaskValidationEventTypes.assertionPassed }.count
    }

    @Test("Retry runs the plan again, and the check that could not run decides the result", arguments: [false, true])
    func retryRunsTheCheck(testCommand: Bool) async throws {
        try await withQueue(try await uncheckedPlan(testCommand: testCommand)) { fixture, queue in
            #expect(fixture.task.events.contains { $0.type == TaskValidationEventTypes.commandNotRun } == testCommand)
            #expect(passedChecks(fixture.task) == 0)
            let (request, source) = try retry(fixture, queue: queue)
            // No step is left, so this approves none.
            #expect(source.launchMode == .approvedPlan && source.planExecutionMode == .fullPlan)
            #expect(source.planSnapshot?.validationContract == Self.plan.validationContract)
            // What the agent finished is not asked for again.
            #expect(source.planSnapshot?.steps.map(\.status) == [.done])
            #expect(fixture.task.events.contains { $0.type == TaskEventTypes.Task.retried.rawValue })
            try await finish(request, fixture)
            #expect(passedChecks(fixture.task) == 1)
            #expect(fixture.task.status == .completed && request.state == .completed)
        }
    }

    /// Stands for the agent's run of the plan, with the checks that follow it.
    @discardableResult
    private func finish(_ request: TaskTurnRequest, _ fixture: Fixture, commandsCanRun: Bool = true) async throws -> TaskRun {
        let run = TaskRun(task: fixture.task)
        if !commandsCanRun { run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"# }
        run.runtimeID = fixture.task.resolvedRuntimeID.rawValue
        fixture.context.insert(run)
        fixture.task.status = .running
        _ = TaskTurnRequestStateMachine.transition(request, to: .admitted)
        _ = TaskTurnRequestStateMachine.transition(request, to: .running, runID: run.id)
        run.setOutput("Nothing was left to do.")
        try fixture.context.save()
        try RuntimeRecoveryTestReceipt.install(task: fixture.task, run: run, context: fixture.context)
        try await settle(fixture, run: run, request: request)
        return run
    }

    @Test("Checks that ran since and failed end the search for a missing one, unless another still did not run", arguments: [true, false])
    func laterAttemptFails(commandsCanRun: Bool) async throws {
        var plan = Self.plan
        plan.validationContract?.assertions.append(.init(id: "notes", description: "Notes", method: .artifact, path: "notes.md"))
        try await withQueue(try await uncheckedPlan(plan)) { fixture, queue in
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("notes.md"))
            let run = try await finish(try retry(fixture, queue: queue).0, fixture, commandsCanRun: commandsCanRun)
            #expect(run.typedStopReason == .validationContractFailed && passedChecks(fixture.task) == (commandsCanRun ? 2 : 1))
            // As a check in a container leaves it. One on the Mac, as here, can
            // leave work behind and blocks any Retry until that is reviewed.
            try RuntimeRecoveryTestReceipt.install(task: fixture.task, run: run, context: fixture.context)
            #expect((try retry(fixture, queue: queue).1.launchMode == .approvedPlan) == !commandsCanRun)
        }
    }

    /// The person approves the next of two steps, and that launch fails.
    private func failNextStep(planID: UUID, _ fixture: Fixture) throws {
        let steps = ["one", "two"].map { TaskPlanPayloadStep(id: $0, title: $0, status: .pending) }
        let plan = TaskPlanPayload(planID: planID, title: "More", goal: "More", steps: steps, validationContract: Self.plan.validationContract)
        TaskPlanService.recordCreated(plan, task: fixture.task, modelContext: fixture.context)
        guard case .success(let submitted) = ExecutionRequestSubmissionService.submitPlan(
            plan: plan, mode: .nextStep, mutation: .existingTask, for: fixture.task, into: fixture.context
        ) else { Issue.record("The step was not sent"); return }
        let request = try #require(try TaskTurnRequestRepository.request(id: submitted.requestID, in: fixture.context))
        _ = TaskTurnRequestStateMachine.transition(request, to: .failed, terminalReason: "runtime_not_started")
        fixture.task.status = .failed
        try fixture.context.save()
        // A launch leaves its own receipt, also when no agent started.
        try RuntimeRecoveryTestReceipt.install(task: fixture.task, run: nil, context: fixture.context)
    }

    @Test("Retry of one approved step does not approve the rest of the plan")
    func keepsTheApprovedMode() async throws {
        try await withQueue(try await uncheckedPlan()) { fixture, queue in
            // An edited plan keeps its ID.
            try failNextStep(planID: Self.plan.planID, fixture)
            let source = try retry(fixture, queue: queue).1
            #expect(source.launchMode == .approvedPlan && source.planExecutionMode == .nextStep)
            #expect(source.planSnapshot?.steps.map(\.id) == ["one", "two"])
        }
    }

    private func verdict(_ fixture: Fixture) throws -> TaskVerificationPresentation {
        TaskContextStateManager.refresh(task: fixture.task)
        let folder = TaskWorkspaceAccess(task: fixture.task).taskFolder
        return TaskPresentationState.verificationPresentation(for: try #require(TaskContextStateManager.load(taskFolder: folder)).verification)
    }

    private func mission(_ fixture: Fixture) throws -> MissionControlPresentation {
        TaskContextStateManager.refresh(task: fixture.task)
        let state = TaskContextStateManager.load(taskFolder: TaskWorkspaceAccess(task: fixture.task).taskFolder)
        return try #require(MissionControlPresentation.build(task: fixture.task, planState: .empty, state: state))
    }

    @Test("A newer verdict replaces that of a plan that could not be checked", arguments: [true, false])
    func newerVerdict(passed: Bool) async throws {
        let fixture = try await uncheckedPlan()
        defer { fixture.cleanup() }
        let unchecked = try verdict(fixture)
        #expect(unchecked.didNotRun && unchecked.title == "Could not be checked" && unchecked.tone == .attention)
        #expect(try mission(fixture).statusTitle == "Could not be checked")
        let shown = try #require(unchecked.detail)
        #expect(shown.contains("The result could not be checked, so it needs your review. The check did not run"))
        #expect(!shown.contains("{") && !shown.localizedCaseInsensitiveContains("failed"))
        let event = TaskEvent(
            task: fixture.task, type: passed ? "task.completed" : "error",
            payload: (passed ? ValidationOutcomeMarker.testsPassed : .testsFailed).rawValue
        )
        event.timestamp = Date().addingTimeInterval(1)
        fixture.context.insert(event)
        #expect(try verdict(fixture).tone == (passed ? .verified : .failed))
        #expect(try !verdict(fixture).didNotRun)
        let newer = try mission(fixture)
        #expect(newer.tone == (passed ? .verified : .failed))
        #expect(newer.statusTitle == (passed ? "Verification passed" : "Verification failed"))
        // What the plan itself still lacks stays in its details.
        #expect(newer.validationSummary.hasPrefix("failed: 0/1 required") && newer.assertionRows.map(\.status) == ["skipped"])
    }

    @Test("A plan that passed is not shown as verified once a newer check did not run")
    func newerCheckDidNotRun() async throws {
        try await withQueue(try await uncheckedPlan()) { fixture, queue in
            try await finish(try retry(fixture, queue: queue).0, fixture)
            #expect(try mission(fixture).statusTitle == "Verified")
            // The test command of a later message.
            let event = TaskEvent(
                task: fixture.task, eventType: TaskEventTypes.Validation.commandNotRun, payload: "The check did not run."
            )
            event.timestamp = Date().addingTimeInterval(1)
            fixture.context.insert(event)
            #expect(try verdict(fixture).didNotRun)
            let shown = try mission(fixture)
            #expect(shown.statusTitle == "Could not be checked" && shown.tone == .attention)
            // What the plan proved stays in its details.
            #expect(shown.validationSummary.hasPrefix("passed: 1/1 required") && shown.assertionRows.map(\.status) == ["passed"])
        }
    }

    @Test("A test command that could not run asks for a review and is not shown as a failure")
    func testCommandNotRun() async throws {
        let fixture = try Fixture(disk: true)
        defer { fixture.cleanup() }
        fixture.task.validationStrategy = .runTests
        fixture.task.testCommand = "make test"
        let (run, request) = try turns.runningTurn(fixture)
        run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"#
        let captured = turns.checkpoint(fixture, request: request)
        try RuntimeTurnSettlementService.capture(captured, task: fixture.task, run: run, modelContext: fixture.context)
        #expect(await RuntimeTurnSettlementService.settle(
            checkpoint: captured, task: fixture.task, run: run, modelContext: fixture.context, autoExport: false
        ))
        #expect(fixture.task.status == .pendingUser)
        let types = Set(fixture.task.events.map(\.type))
        #expect(types.contains(TaskValidationEventTypes.commandNotRun))
        #expect(!types.contains("error") && !types.contains("task.completed"))
        #expect(fixture.task.events.contains {
            $0.type == "system.info" && $0.payload.hasPrefix("The result could not be checked, so it needs your review. The check did not run")
        })
        #expect(try verdict(fixture).didNotRun)
    }

    @Test("Another plan, or one whose check ran since, is retried as before", arguments: [false, true])
    func onlyTheUncheckedPlan(checkedSince: Bool) async throws {
        try await withQueue(try await uncheckedPlan()) { fixture, queue in
            if checkedSince {
                try await finish(try retry(fixture, queue: queue).0, fixture)
                #expect(passedChecks(fixture.task) == 1)
            }
            try failNextStep(planID: checkedSince ? Self.plan.planID : UUID(), fixture)
            #expect(try retry(fixture, queue: queue).1.launchMode != .approvedPlan)
        }
    }

    @Test("After one approved step, Retry repeats that step and never goes on to the next", arguments: [false, true])
    func oneStepWithATestCommand(stepIsDone: Bool) async throws {
        try await withQueue(try Fixture(disk: true)) { fixture, queue in
            fixture.task.validationStrategy = .runTests
            fixture.task.testCommand = "make test"
            let plan = TaskPlanPayload(
                title: "Two", goal: "Two", steps: [.init(id: "one", title: "One"), .init(id: "two", title: "Two")],
                validationContract: Self.plan.validationContract
            )
            TaskPlanService.recordCreated(plan, task: fixture.task, modelContext: fixture.context)
            let approved = RuntimeTurnSettlementService.ApprovedPlan(plan: plan, step: plan.steps[0])
            let (run, request) = try turns.runningTurn(fixture, plan: approved)
            run.executionEnvironmentSnapshotJSON = #"{"kind":"of a newer ASTRA"}"#
            if stepIsDone {
                TaskPlanService.recordStepProgress(type: TaskPlanEventTypes.stepCompleted, planID: plan.planID, stepID: "one",
                    status: .done, task: fixture.task, modelContext: fixture.context, run: run)
            }
            let captured = turns.checkpoint(fixture, request: request, plan: approved)
            try RuntimeTurnSettlementService.capture(captured, task: fixture.task, run: run, modelContext: fixture.context)
            #expect(await RuntimeTurnSettlementService.settle(
                checkpoint: captured, task: fixture.task, run: run, modelContext: fixture.context, autoExport: false
            ))
            #expect(request.state == .failed && fixture.task.status == .pendingUser)
            guard stepIsDone else {
                let source = try retry(fixture, queue: queue).1
                #expect(source.launchMode == .approvedPlan && source.planExecutionMode == .nextStep)
                return
            }
            #expect(TaskLifecycleCoordinator(modelContext: fixture.context, taskQueue: queue).retryTask(fixture.task) == nil)
            #expect(try TaskTurnRequestRepository.requests(for: fixture.task, in: fixture.context).last?.id == request.id)
            #expect(fixture.task.events.contains { $0.payload.hasPrefix("The step you approved is done") })
        }
    }

    enum Edit: CaseIterable, Sendable { case addedStep, changedCheck, draftAgain }

    private func save(_ plan: TaskPlanPayload, _ fixture: Fixture) throws {
        TaskPlanService.recordUpdated(plan, task: fixture.task, modelContext: fixture.context)
        try fixture.context.save()
    }

    @Test("Retry never approves what changed in the plan, and says how to go on", arguments: Edit.allCases)
    func changedPlan(_ edit: Edit) async throws {
        try await withQueue(try await uncheckedPlan()) { fixture, queue in
            let approved = try #require(TaskPlanService.reconstruct(for: fixture.task).plan)
            var changed = approved
            switch edit {
            case .addedStep, .draftAgain: changed.steps.append(.init(id: "deploy", title: "Deploy"))
            case .changedCheck: changed.validationContract?.assertions[0].command = "make deploy"
            }
            if edit == .draftAgain {
                TaskPlanService.recordExecutionFailed(planID: approved.planID, task: fixture.task, modelContext: fixture.context, reason: "failed")
            }
            try save(changed, fixture)
            #expect((TaskPlanService.reconstruct(for: fixture.task).lifecycleStatus == .draft) == (edit == .draftAgain))
            let before = try TaskTurnRequestRepository.requests(for: fixture.task, in: fixture.context).count
            #expect(TaskLifecycleCoordinator(modelContext: fixture.context, taskQueue: queue).retryTask(fixture.task) == nil)
            #expect(try TaskTurnRequestRepository.requests(for: fixture.task, in: fixture.context).count == before)
            #expect(fixture.task.status == .pendingUser)
            let notice = try #require(fixture.task.events.first { $0.payload.hasPrefix("The plan changed after you approved it") })
            #expect(notice.payload.contains(edit == .addedStep ? "from its card" : "Undo the changes"))
            // The person's changes are still there, and undoing them is enough.
            #expect(TaskPlanService.reconstruct(for: fixture.task).plan?.steps.map(\.id) == changed.steps.map(\.id))
            try save(approved, fixture)
            let source = try retry(fixture, queue: queue).1
            #expect(source.launchMode == .approvedPlan && source.planSnapshot?.steps.map(\.id) == ["verify"])
            #expect(source.planSnapshot?.validationContract == Self.plan.validationContract)
        }
    }

    @Test("Retry stays with the plan when its new run did not get as far as the check")
    func secondRetry() async throws {
        try await withQueue(try await uncheckedPlan()) { fixture, queue in
            let (request, _) = try retry(fixture, queue: queue)
            // For example because Docker was still off.
            _ = TaskTurnRequestStateMachine.transition(request, to: .failed, terminalReason: "runtime_not_started")
            fixture.task.status = .failed
            try fixture.context.save()
            #expect(try retry(fixture, queue: queue).1.launchMode == .approvedPlan)
        }
    }

    @Test("A message that failed after the plan is what Retry sends again")
    func laterMessage() async throws {
        try await withQueue(try await uncheckedPlan()) { fixture, queue in
            guard case .success(let submitted) = ExecutionRequestSubmissionService.submitFollowUp(
                message: "Rename the file", for: fixture.task, into: fixture.context
            ) else { Issue.record("The message was not sent"); return }
            let request = try #require(try TaskTurnRequestRepository.request(id: submitted.requestID, in: fixture.context))
            _ = TaskTurnRequestStateMachine.transition(request, to: .failed, terminalReason: "runtime_not_started")
            fixture.task.status = .failed
            try fixture.context.save()
            #expect(try retry(fixture, queue: queue).1.launchMode == .continuation)
        }
    }
}
