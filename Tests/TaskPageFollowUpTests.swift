import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The message that a task gets when the person gives its page back.
@Suite("Page follow-up", .serialized)
@MainActor
struct TaskPageFollowUpTests {
    /// It has no worker, so a message is saved and nothing starts.
    private let queue = TaskQueue(poolSize: 0)

    /// What waits to run, and what has ended.
    private func requests(of task: AgentTask, in fixture: RoutineFixture) throws -> [TaskTurnRequest] {
        try TaskTurnRequestRepository.requests(for: task, in: fixture.context)
    }

    private func finish(_ fixture: RoutineFixture) async {
        await queue.cancelAllAndWait()
        await fixture.finish()
    }

    @Test("The task gets the words of the person, as one message", arguments: [
        (TaskPageWait.signIn, "I signed in. Continue."),
        (TaskPageWait.control, "You can use the page again. Continue.")
    ])
    func sends(wait: TaskPageWait, text: String) async throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Read the report", .completed)
        try fixture.context.save()

        #expect(TaskPageFollowUp.send(after: wait, to: task, taskQueue: queue, modelContext: fixture.context))

        let request = try #require(try requests(of: task, in: fixture).first)
        let message = try #require(TaskHistoryRead.event(id: request.messageEventID, in: task))
        #expect(message.type == TaskEventTypes.Conversation.userMessage.rawValue)
        #expect(message.payload.contains(text))
        #expect(try TaskTurnRequestRepository.activeRequests(for: task, in: fixture.context).map(\.id) == [request.id])

        // A request that is still open only delays a message, so it is not sent.
        #expect(!TaskPageFollowUp.send(after: wait, to: task, taskQueue: queue, modelContext: fixture.context))
        #expect(try requests(of: task, in: fixture).count == 1)
        await finish(fixture)
    }

    @Test("A task that has ended in any way goes on", arguments: [
        TaskStatus.pendingUser, .completed, .failed, .budgetExceeded
    ])
    func ended(status: TaskStatus) throws {
        let fixture = try RoutineFixture()
        #expect(TaskPageFollowUp.canSend(to: fixture.task("Ended", status), in: fixture.context))
    }

    @Test("A task that asks for a permission waits for that answer first")
    func permission() throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Asks", .pendingUser)
        TaskRuntimePermissionOpenRequestStore.recordOpenRequest(payload: "Allow this command?", task: task)
        #expect(!TaskPageFollowUp.canSend(to: task, in: fixture.context))
        TaskRuntimePermissionOpenRequestStore.closeAllOpenRequests(for: task)
        #expect(TaskPageFollowUp.canSend(to: task, in: fixture.context))
    }

    @Test("Nothing is sent to a task that runs, waits for its turn, is a draft or was stopped", arguments: [
        TaskStatus.running, .queued, .draft, .cancelled
    ])
    func busy(status: TaskStatus) async throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Busy", status)
        try fixture.context.save()
        #expect(!TaskPageFollowUp.send(after: .control, to: task, taskQueue: queue, modelContext: fixture.context))
        #expect(try requests(of: task, in: fixture).isEmpty)
        #expect(task.status == status)
        await finish(fixture)
    }

    @Test("Nothing is sent to a closed task, in an archived workspace, or to a deleted task")
    func closed() async throws {
        let fixture = try RoutineFixture()
        let closed = fixture.task("Closed")
        closed.isDone = true
        let archived = fixture.task("Archived")
        let deleted = fixture.task("Deleted")
        try fixture.context.save()

        TaskPageFollowUp.send(after: .signIn, to: closed, taskQueue: queue, modelContext: fixture.context)
        #expect(closed.isDone)
        #expect(try requests(of: closed, in: fixture).isEmpty)

        fixture.workspace.archivedAt = Date()
        TaskPageFollowUp.send(after: .signIn, to: archived, taskQueue: queue, modelContext: fixture.context)
        #expect(try requests(of: archived, in: fixture).isEmpty)
        fixture.workspace.archivedAt = nil

        fixture.context.delete(deleted)
        try fixture.context.save()
        #expect(!TaskPageFollowUp.canSend(to: deleted, in: fixture.context))
        await finish(fixture)
    }

    @Test("A fork whose files another task uses keeps the reason, and no message")
    func readOnlyFork() async throws {
        let fixture = try RoutineFixture(hasFolder: true)
        let source = fixture.task("Source")
        let run = fixture.add("Done.", to: source, at: Date())
        try fixture.context.save()
        let fork = try AgentTask.fork(
            from: source, upToRun: run,
            options: TaskForkOptions(repository: TaskForkRepositorySnapshot(
                rootPath: fixture.root.path, branch: "main", headSHA: "12345678", isDirty: false
            )),
            in: fixture.context
        )
        fork.status = .completed
        source.status = .running
        try fixture.context.save()
        let reason = try #require(TaskForkPolicyService.readOnlyReason(for: fork))

        #expect(!TaskPageFollowUp.send(after: .control, to: fork, taskQueue: queue, modelContext: fixture.context))
        #expect(try TaskTurnRequestRepository.activeRequests(for: fork, in: fixture.context).isEmpty)
        #expect(TaskHistoryRead.records(for: fork, ofTypes: [TaskEventTypes.System.info.rawValue])
            .contains { $0.payload == reason })
        await finish(fixture)
    }

    @Test("It runs with the permissions that the composer of the task shows")
    func policy() throws {
        let fixture = try RoutineFixture()
        let task = fixture.task("Policy")
        try fixture.context.save()
        #expect(TaskPageFollowUp.policyLevel(for: task, defaults: InMemoryDefaults()) == .review)
        #expect(TaskPageFollowUp.policyLevel(
            for: task, defaults: InMemoryDefaults([AppStorageKeys.skipPermissions: true])) == .autonomous)
        #expect(TaskPageFollowUp.policyLevel(for: task, defaults: InMemoryDefaults(
            [AppStorageKeys.defaultAgentPolicyLevel: AgentPolicyLevel.autonomous.rawValue])) == .autonomous)

        // What the person chose for this task wins.
        TaskPolicyStore.recordSelection(level: .review, task: task, modelContext: fixture.context, source: "test")
        try fixture.context.save()
        #expect(TaskPageFollowUp.policyLevel(
            for: task, defaults: InMemoryDefaults([AppStorageKeys.skipPermissions: true])) == .review)
    }
}
