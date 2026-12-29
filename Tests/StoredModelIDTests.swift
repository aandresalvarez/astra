import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// A sent task launches only when its saved request is recognised as its own.
/// The request, and every runtime receipt after it, keeps the task's row
/// identity as JSON. On macOS 15 the identity read back is not `==` to the live
/// one, so ASTRA saved each request, did not recognise it, and started nothing.
///
/// What each macOS answers differs, so these assertions matter most on the
/// oldest one ASTRA supports; CI runs a newer one.
@Suite("A stored owner is recognised as the live task", .serialized)
@MainActor
struct StoredModelIDTests {
    @MainActor
    private struct Fixture {
        let container: ModelContainer
        let url: URL?
        var context: ModelContext { container.mainContext }

        init(onDisk: Bool = false, reopening existing: URL? = nil) throws {
            url = existing ?? (onDisk ? FileManager.default.temporaryDirectory
                .appendingPathComponent("stored-owner-\(UUID().uuidString)")
                .appendingPathComponent("test.store") : nil)
            if let url {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            container = try ModelContainer(for: ASTRASchema.current, configurations: url
                .map { ModelConfiguration(url: $0) } ?? ModelConfiguration(isStoredInMemoryOnly: true))
        }

        func task(_ title: String) throws -> AgentTask {
            let task = AgentTask(title: title, goal: title)
            task.status = .queued
            context.insert(task)
            try context.save()
            return task
        }

        func send(_ task: AgentTask) throws -> TaskTurnRequest {
            let id = try ExecutionRequestSubmissionService.submitInitial(for: task, into: context).get().requestID
            return try #require(try TaskTurnRequestRepository.request(id: id, in: context))
        }

        func removeFiles() {
            if let url { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
    }

    @Test("A stored identity equals the live one it came from, and only that one", arguments: [false, true])
    func storedIdentityMatchesItsRow(onDisk: Bool) throws {
        let fixture = try Fixture(onDisk: onDisk)
        defer { fixture.removeFiles() }
        let task = try fixture.task("A"), other = try fixture.task("B")

        let written = try JSONEncoder().encode(task.storedModelID)
        let read = try JSONDecoder().decode(StoredModelID.self, from: written)
        #expect(read == task.storedModelID)
        #expect(read != other.storedModelID)
        #expect(Set([read, task.storedModelID, other.storedModelID]).count == 2)
        #expect(fixture.context.model(for: read.lookupID) === task)

        // Files written before this type existed hold the bare identifier.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bare = try encoder.encode(task.persistentModelID)
        #expect(try encoder.encode(task.storedModelID) == bare)
        #expect(try JSONDecoder().decode(StoredModelID.self, from: bare) == task.storedModelID)
    }

    @Test("The request a send saves belongs to the task that sent it", arguments: [false, true])
    func requestResolvesToItsSender(onDisk: Bool) throws {
        let fixture = try Fixture(onDisk: onDisk)
        defer { fixture.removeFiles() }
        let task = try fixture.task("Sent"), other = try fixture.task("Other")
        let request = try fixture.send(task)

        #expect(try TaskTurnRequestOwnership.resolve(request, in: fixture.context) === task)
        #expect(try TaskTurnRequestRepository.activeRequests(for: task, in: fixture.context).map(\.id) == [request.id])
        #expect(try TaskTurnRequestRepository.activeRequests(for: other, in: fixture.context).isEmpty)
        // A second press of "Run task" finds that request, so its number moves on.
        #expect(try TaskTurnRequestRepository.nextSequence(for: task, in: fixture.context) == 2)
        #expect(try ExecutionRequestAdmissionScheduler.projection(in: fixture.context).ordered.map(\.request.id) == [request.id])
    }

    @Test("A saved request still belongs to its task after ASTRA is opened again")
    func requestResolvesAfterReopening() throws {
        let first = try Fixture(onDisk: true)
        defer { first.removeFiles() }
        let task = try first.task("Sent")
        let requestID = try first.send(task).id

        let second = try Fixture(reopening: first.url)
        let request = try #require(try TaskTurnRequestRepository.request(id: requestID, in: second.context))
        #expect(try TaskTurnRequestOwnership.resolve(request, in: second.context)?.id == task.id)
        let summary = TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: second.context, autoExportWorkspaces: false)
        #expect(summary.terminalized == 0)
        #expect(request.state == .waitingForWorker)
        withExtendedLifetime((first.container, second.container)) {}
    }

    @Test("A runtime receipt read back is its task's own, not another task's hold")
    func receiptBelongsToItsTask() throws {
        let fixture = try Fixture()
        let task = try fixture.task("Running"), other = try fixture.task("Other")
        let store = RuntimeExecutionOwner.store(in: fixture.context)
        defer { try? FileManager.default.removeItem(at: store.root) }
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: fixture.context, maxRunSeconds: 60))
        defer { owner.finish() }

        let read = try #require(try RuntimeTaskOwnerJournal.read(task: task, context: fixture.context))
        #expect(read.taskOwnerID == task.storedModelID)
        #expect(read == owner.record)
        #expect(try RuntimeTaskOwnerJournal.read(task: other, context: fixture.context) == nil)
        #expect(try RuntimeReservationRelease.owner(of: read, context: fixture.context) === task)
    }

    @Test("A request that names no task fails with a reason the person can read")
    func unmatchedRequestSaysSo() async throws {
        let fixture = try Fixture()
        let task = try fixture.task("Sent")
        let request = try fixture.send(task)
        request.executionPolicySnapshotJSON = #"{"taskOwnerID":null}"#
        try fixture.context.save()

        let queue = TaskQueue(poolSize: 0)
        await queue.signalExecutionRequest(id: request.id, task: task, modelContext: fixture.context).value

        #expect(!queue.hasProcessingLoop)
        #expect(request.state == .failed)
        #expect(request.terminalReason == "task_owner_unresolved")
        let notices = TaskHistoryRead.events(for: task, ofTypes: [TaskEventTypes.System.error.rawValue]).map(\.payload)
        #expect(notices == [TaskQueue.unresolvedOwnerNotice])
        // Saved, not only shown: another context reads both.
        let saved = ModelContext(fixture.container)
        #expect(try TaskTurnRequestRepository.request(id: request.id, in: saved)?.state == .failed)
        let type = TaskEventTypes.System.error.rawValue
        #expect(try saved.fetchCount(FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.type == type })) == 1)
        #expect(await queue.cancelAllAndWait())
    }

    @Test("First turns saved by repeated presses run once after an update")
    func repeatedFirstTurnsRunOnce() throws {
        let fixture = try Fixture()
        let task = try fixture.task("Pressed four times"), other = try fixture.task("Pressed once")
        let pressed = try (0..<4).map { press in
            let request = try fixture.send(task)
            request.submittedAt = Date(timeIntervalSince1970: 1_000 + Double(press))
            return request
        }
        let single = try fixture.send(other)
        try fixture.context.save()

        TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: fixture.context, autoExportWorkspaces: false)

        #expect(pressed.map(\.state) == [.cancelled, .cancelled, .cancelled, .waitingForWorker])
        #expect(pressed.dropLast().allSatisfy { $0.terminalReason == "repeated_first_turn" })
        #expect(single.state == .waitingForWorker)
    }

    @Test("A message sent between two first turns still runs after the one that stays", arguments: [false, true])
    func followUpKeepsItsPlace(sameSequence: Bool) throws {
        let fixture = try Fixture()
        let task = try fixture.task("Pressed, wrote, pressed")
        let requests = try (0..<3).map { index in
            let request = try fixture.send(task)
            request.submittedAt = Date(timeIntervalSince1970: 1_000 + Double(index))
            // What the affected versions saved on macOS 15.
            if sameSequence { request.sequence = 1 }
            return request
        }
        requests[1].kind = .followUp
        try fixture.context.save()

        TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: fixture.context, autoExportWorkspaces: false)

        #expect(requests.map(\.state) == [.cancelled, .waitingForWorker, .waitingForWorker])
        let next = try ExecutionRequestAdmissionScheduler.projection(in: fixture.context).ordered.map(\.request.id)
        #expect(next == [requests[2].id])
    }

    @Test("Which first turns are repeated does not depend on the order they are read in", arguments: [
        [0, 1, 2], [2, 1, 0], [1, 2, 0], [2, 0, 1]
    ])
    func repeatedFirstTurnsIgnoreReadingOrder(times: [Int]) throws {
        let fixture = try Fixture()
        let task = try fixture.task("Pressed around a scheduled run")
        // Saved in this order; pressed at 0 and 2, scheduled at 1.
        let requests = try times.map { time in
            let request = try fixture.send(task)
            request.submittedAt = Date(timeIntervalSince1970: 1_000 + Double(time))
            if time == 1 { request.kind = .scheduled }
            return request
        }
        try fixture.context.save()

        TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: fixture.context, autoExportWorkspaces: false)

        #expect(requests.map(\.state) == times.map { $0 == 1 ? .waitingForWorker : .cancelled })
    }

    @Test("Another copy's first turn does not replace this copy's")
    func copiesKeepTheirOwnFirstTurn() throws {
        let fixture = try Fixture()
        let task = try fixture.task("Original"), copy = try fixture.task("Imported copy")
        copy.id = task.id
        try fixture.context.save()
        let requests = [try fixture.send(task), try fixture.send(copy)]

        TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: fixture.context, autoExportWorkspaces: false)

        #expect(requests.map(\.state) == [.waitingForWorker, .waitingForWorker])
    }

    @Test("A first turn saved beside another kind of launch", arguments: [
        (TaskExecutionRequestKind.scheduled, TaskTurnRequestState.cancelled), (.retry, .cancelled), (.followUp, .waitingForWorker)
    ])
    func firstTurnBesideAnotherLaunch(kind: TaskExecutionRequestKind, expected: TaskTurnRequestState) throws {
        let fixture = try Fixture()
        let task = try fixture.task("Sent")
        let earlier = try fixture.send(task), first = try fixture.send(task)
        earlier.kind = kind
        earlier.submittedAt = Date(timeIntervalSince1970: 1_000)
        first.submittedAt = Date(timeIntervalSince1970: 1_001)
        try fixture.context.save()

        TaskTurnRequestRecoveryService.recoverInterruptedRequests(
            modelContext: fixture.context, autoExportWorkspaces: false)

        #expect(first.state == expected)
        #expect(earlier.state == .waitingForWorker)
    }
}
