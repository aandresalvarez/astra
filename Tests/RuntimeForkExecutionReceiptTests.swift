import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// A fork copies its source's runs and ownership audits. The source's receipt
/// settled that execution, so the fork must not need a receipt of its own until
/// it runs work of its own; a task whose own audits lost their receipt stays blocked.
@Suite("Fork execution receipt", .serialized)
@MainActor
struct RuntimeForkExecutionReceiptTests {
    private func ownershipAudits(_ task: AgentTask) -> [TaskEvent] {
        task.events.filter { $0.type == TaskEventTypes.System.runtimeExecutionOwnership.rawValue }
    }

    private func deleteReceipt(of task: AgentTask, context: ModelContext) throws {
        let lease = try RuntimeExecutionOwner.store(in: context).acquire(taskID: task.id, taskOwnerID: task.persistentModelID)
        try FileManager.default.removeItem(at: lease.recordURL)
    }

    private func acquire(_ task: AgentTask, _ h: HeadlessChatHarness) -> RuntimeExecutionOwner? {
        RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60,
            newUserTurn: true, newUserRequest: true)
    }

    /// A source task whose one run this app's journal owned and settled.
    private func trackedSource(_ h: HeadlessChatHarness) throws -> (AgentTask, TaskRun) {
        let source = h.makeTask(runtime: .claudeCode, goal: "Synthetic", model: "claude-sonnet-4-6")
        let owner = try #require(acquire(source, h))
        let run = TaskRun(task: source)
        h.context.insert(run)
        try owner.bind(run: run)
        run.status = .completed
        run.typedStopReason = .completed
        run.completedAt = Date()
        source.status = .completed
        owner.finish()
        try h.context.save()
        return (source, run)
    }

    private func ownRun(_ fork: AgentTask, _ h: HeadlessChatHarness, stopReason: TaskRunStopReason) {
        let own = TaskRun(task: fork)
        own.startedAt = Date().addingTimeInterval(1)
        own.status = .completed
        own.typedStopReason = stopReason
        own.completedAt = Date().addingTimeInterval(2)
        h.context.insert(own)
    }

    @Test("A fork of a journal-tracked task admits its first follow-up")
    func forkOfTrackedTaskAdmitsFirstFollowUp() throws {
        let h = try HeadlessChatHarness(persistentStore: true)
        defer { h.cleanup() }
        let (source, run) = try trackedSource(h)
        #expect(!ownershipAudits(source).isEmpty)

        let fork = try AgentTaskForkService.fork(from: source, upToRun: run, in: h.context)
        try h.context.save()
        // The fork carries the source's audits and run, as the conversation history does.
        #expect(!ownershipAudits(fork).isEmpty)
        #expect(fork.runs.count == 1)
        #expect(try RuntimeExecutionOwner.existing(task: fork, context: h.context) == nil)

        #expect(RuntimeExecutionOwner.startsFromInheritedHistory(fork))
        #expect(!RuntimeExecutionOwner.requiresExistingReceipt(fork))
        #expect(RuntimeRecoveryPresentation.blockedMessage(task: fork, context: h.context) == nil)
        let owner = try #require(acquire(fork, h))
        // The copied run was settled by the source, not by an older ASTRA version.
        #expect(owner.record.legacySettledRunID == nil)
        #expect(!fork.events.contains { $0.payload.contains("older ASTRA version that kept no execution receipt") })
        #expect(!fork.events.contains { $0.payload.contains("receipt is missing") })
        // The fork's own turn binds its run, as the worker does, which audits it.
        let ownRun = TaskRun(task: fork)
        h.context.insert(ownRun)
        try owner.bind(run: ownRun)
        ownRun.status = .completed
        ownRun.typedStopReason = .completed
        ownRun.completedAt = Date()
        owner.finish()
        try h.context.save()

        // Once the fork has run under its own receipt, losing that receipt blocks it.
        #expect(!RuntimeExecutionOwner.startsFromInheritedHistory(fork))
        try deleteReceipt(of: fork, context: h.context)
        #expect(RuntimeExecutionOwner.requiresExistingReceipt(fork))
        #expect(acquire(fork, h) == nil)
    }

    @Test("A task with its own ownership audits and no receipt stays blocked")
    func trackedTaskWithoutReceiptStaysBlocked() throws {
        let h = try HeadlessChatHarness(persistentStore: true)
        defer { h.cleanup() }
        let (source, _) = try trackedSource(h)
        try deleteReceipt(of: source, context: h.context)

        #expect(RuntimeExecutionOwner.requiresExistingReceipt(source))
        #expect(RuntimeRecoveryPresentation.blockedMessage(task: source, context: h.context)?.contains("receipt is missing") == true)
        #expect(acquire(source, h) == nil)
    }

    @Test("A fork with a run past its fork point still needs a receipt",
          arguments: ["ownRun", "providerSession", "unattributedAudit", "legacyRunCount", "legacyNoCheckpoint"])
    func forkWithItsOwnHistoryStaysBlocked(fault: String) throws {
        let h = try HeadlessChatHarness(persistentStore: true)
        defer { h.cleanup() }
        let (source, run) = try trackedSource(h)
        let fork = try AgentTaskForkService.fork(from: source, upToRun: run, in: h.context)
        switch fault {
        case "ownRun":
            ownRun(fork, h, stopReason: .completed)
        case "legacyRunCount":
            // Older forks stored the copied-run count, which admits one more run.
            fork.forkedAtRunIndex = fork.runs.count
            ownRun(fork, h, stopReason: .runtimeConnectionLost)
        case "legacyNoCheckpoint":
            fork.forkedAtRunIndex = fork.runs.count
            for event in fork.events where event.type == TaskEventTypes.Task.checkpoint.rawValue {
                h.context.delete(event)
            }
            ownRun(fork, h, stopReason: .runtimeConnectionLost)
        case "providerSession":
            fork.sessionId = "fork-session"
        case "unattributedAudit":
            h.context.insert(TaskEvent(task: fork, eventType: TaskEventTypes.System.runtimeExecutionOwnership, payload: "{}"))
        default:
            Issue.record("Unknown fault \(fault)")
        }
        try h.context.save()

        #expect(!RuntimeExecutionOwner.startsFromInheritedHistory(fork))
        #expect(RuntimeExecutionOwner.requiresExistingReceipt(fork))
        #expect(acquire(fork, h) == nil)
    }
}
