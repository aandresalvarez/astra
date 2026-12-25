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

    private static let plan = TaskPlanPayload(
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
    private func uncheckedPlan() async throws -> Fixture {
        let fixture = try Fixture(disk: true)
        try "test:\n\t@true\n".write(to: fixture.root.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        TaskPlanService.recordCreated(Self.plan, task: fixture.task, modelContext: fixture.context)
        let (run, request) = try turns.runningTurn(fixture, plan: .init(plan: Self.plan, step: nil))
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

    private func passedChecks(_ task: AgentTask) -> Int {
        task.events.filter { $0.type == TaskValidationEventTypes.assertionPassed }.count
    }

    @Test("Retry runs the plan again, and the check that could not run decides the result")
    func retryRunsTheCheck() async throws {
        let fixture = try await uncheckedPlan()
        defer { fixture.cleanup() }
        let queue = TaskQueue(poolSize: 0)
        defer { queue.cancelAll() }
        #expect(passedChecks(fixture.task) == 0)
        let (request, source) = try retry(fixture, queue: queue)
        #expect(source.launchMode == .approvedPlan && source.planExecutionMode == .fullPlan)
        #expect(source.planSnapshot?.validationContract == Self.plan.validationContract)
        // What the agent finished is not asked for again.
        #expect(source.planSnapshot?.steps.map(\.status) == [.done])
        #expect(fixture.task.events.contains { $0.type == TaskEventTypes.Task.retried.rawValue })

        let run = TaskRun(task: fixture.task)
        run.runtimeID = fixture.task.resolvedRuntimeID.rawValue
        fixture.context.insert(run)
        fixture.task.status = .running
        _ = TaskTurnRequestStateMachine.transition(request, to: .admitted)
        _ = TaskTurnRequestStateMachine.transition(request, to: .running, runID: run.id)
        run.setOutput("Nothing was left to do.")
        try fixture.context.save()
        try RuntimeRecoveryTestReceipt.install(task: fixture.task, run: run, context: fixture.context)
        try await settle(fixture, run: run, request: request)
        #expect(passedChecks(fixture.task) == 1)
        #expect(fixture.task.status == .completed && request.state == .completed)
    }

    @Test("Retry stays with the plan when its new run did not get as far as the check")
    func secondRetry() async throws {
        let fixture = try await uncheckedPlan()
        defer { fixture.cleanup() }
        let queue = TaskQueue(poolSize: 0)
        defer { queue.cancelAll() }
        let (request, _) = try retry(fixture, queue: queue)
        // For example because Docker was still off.
        _ = TaskTurnRequestStateMachine.transition(request, to: .failed, terminalReason: "runtime_not_started")
        fixture.task.status = .failed
        try fixture.context.save()
        #expect(try retry(fixture, queue: queue).1.launchMode == .approvedPlan)
    }

    @Test("A message that failed after the plan is what Retry sends again")
    func laterMessage() async throws {
        let fixture = try await uncheckedPlan()
        defer { fixture.cleanup() }
        let queue = TaskQueue(poolSize: 0)
        defer { queue.cancelAll() }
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
