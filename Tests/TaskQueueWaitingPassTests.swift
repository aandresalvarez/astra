import Foundation
import Testing
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A request waits for a folder another task holds. The dispatch loop looks
/// again on every pass, and each look used to ask that request's admission in
/// full, reading its journal, its lineage and its history on the main actor.
/// These pin that a pass whose inputs did not change asks nothing, and that
/// each change that can matter is asked about on the next pass, whether or not
/// it woke the loop.
@Suite("Waiting passes that nothing changed", .serialized)
@MainActor
struct TaskQueueWaitingPassTests {
    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let workspace: Workspace
        let queue: TaskQueue
        let request: TaskTurnRequest
        let claims: [TaskResourceLockClaim]
    }

    private func submitted(_ title: String, in workspace: Workspace, context: ModelContext) throws -> TaskTurnRequest {
        let task = AgentTask(title: title, goal: "Wait for the folder", workspace: workspace)
        task.status = .queued
        context.insert(task)
        let submission = try #require(try? ExecutionRequestSubmissionService.submitInitial(for: task, into: context).get())
        return try #require(try TaskTurnRequestRepository.request(id: submission.requestID, in: context))
    }

    /// Another task at work in the same folder, holding it in this process.
    private func holding(_ claims: [TaskResourceLockClaim], by holder: UUID) -> [TaskResourceLockClaim] {
        claims.filter { $0.resourceKind == .workspace }.map {
            TaskResourceLockClaim(taskID: holder, resourceKey: $0.resourceKey, accessMode: .write, runMode: "task")
        }
    }

    private func blockedRequest(root: String) throws -> Fixture {
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let workspace = Workspace(name: "Waiting passes", primaryPath: root)
        context.insert(workspace)
        let request = try submitted("Waits", in: workspace, context: context)
        let task = try #require(try TaskTurnRequestOwnership.resolve(request, in: context))
        let queue = TaskQueue(poolSize: 1, sandboxEnforcementProvider: { .bestEffort })
        queue.waitingPassFallback = .milliseconds(20)
        let claims = queue.resourceLockClaims(for: request, task: task, runMode: "request")
        queue.localResourceLocks = holding(claims, by: UUID())
        try #require(!queue.localResourceLocks.isEmpty)
        return Fixture(container: container, context: context, workspace: workspace, queue: queue,
                       request: request, claims: claims)
    }

    /// Bounded by a count of polls, not by time: a loop that stops passing
    /// fails here instead of hanging the suite.
    private func passes(_ queue: TaskQueue, reach count: Int) async -> Bool {
        for _ in 0..<10_000 {
            if queue.waitingOwnershipPasses >= count { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    /// The passes that ask admission in full: the first, the one after each
    /// pass that asks the release rule, and the one after each change.
    private func expectedAsks(through pass: Int, changedAfter changes: [Int] = []) -> Int {
        (1...pass).filter { $0 == 1 || $0 % TaskQueue.waitingOwnershipRefreshInterval == 1 || changes.contains($0 - 1) }.count
    }

    private func temporaryRoot() throws -> String {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-waiting-pass-\(UUID().uuidString)", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    @Test("A waiting pass whose inputs did not change asks admission nothing")
    func unchangedPassesAskNothing() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let f = try blockedRequest(root: root)
        #expect(f.queue.processQueueIfIdle(modelContext: f.context))
        #expect(await passes(f.queue, reach: 2))
        let banner = f.request.blockerSummary
        #expect(f.request.state == .waitingForResource && banner != nil)

        #expect(await passes(f.queue, reach: 3 * TaskQueue.waitingOwnershipRefreshInterval))
        let made = f.queue.waitingOwnershipPasses
        // Every pass used to ask. Now the first does, and the pass after each
        // one that asks the release rule, for what changed without a signal.
        #expect(f.queue.observedAdmissionPassCount == expectedAsks(through: made))
        #expect(f.queue.observedAdmissionPassCount < made / 2)
        // What the waiting request shows, and that it still waits, are unchanged.
        #expect(f.request.state == .waitingForResource)
        #expect(f.request.blockerSummary == banner)
        #expect(f.queue.activeTasks.isEmpty)
        #expect(await f.queue.cancelAllAndWait())
    }

    @Test("A task that only waits for a folder leaves App Nap alone")
    func waitingDoesNotHoldAppNap() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let f = try blockedRequest(root: root)
        let recorder = AppNapHoldRecorder()
        f.queue.appNapHold = AppNapHold(reason: "Test", system: recorder.system)
        #expect(f.queue.processQueueIfIdle(modelContext: f.context))
        #expect(await passes(f.queue, reach: 3))
        // The dispatch loop is running, and can be for hours: another task may
        // hold the folder all night. Only a worker with a run holds.
        #expect(f.request.state == .waitingForResource && f.queue.hasProcessingLoop)
        #expect(recorder.beginCount == 0)
        #expect(await f.queue.cancelAllAndWait())
        #expect(recorder.beginCount == 0)
    }

    @Test("A wake, a lock that changes in memory, and a request saved without a wake are each asked about at once")
    func everyChangeIsAskedAbout() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let f = try blockedRequest(root: root)
        #expect(f.queue.processQueueIfIdle(modelContext: f.context))
        var changes: [Int] = []
        func change(_ make: () throws -> Void) async throws {
            let before = f.queue.waitingOwnershipPasses
            try make()
            changes.append(before)
            #expect(await passes(f.queue, reach: before + 3))
            let made = f.queue.waitingOwnershipPasses
            #expect(f.queue.observedAdmissionPassCount == expectedAsks(through: made, changedAfter: changes))
        }
        #expect(await passes(f.queue, reach: 3))

        // A wake: a lock released, a run ended, a request sent or cancelled.
        try await change { f.queue.wakeDispatchWaiters() }
        // The locks held in this process change without a wake.
        let holder = UUID()
        try await change { f.queue.localResourceLocks = holding(f.claims, by: holder) }
        #expect(f.request.blockingTaskID == holder)
        // Another request is saved for the same folder and nothing wakes the loop.
        var other: TaskTurnRequest?
        try await change { other = try submitted("Also waits", in: f.workspace, context: f.context) }
        #expect(other?.state == .waitingForResource)

        #expect(f.request.state == .waitingForResource)
        #expect(f.queue.activeTasks.isEmpty)
        #expect(await f.queue.cancelAllAndWait())
    }
}
