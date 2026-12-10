import Foundation
import SwiftData
import Testing
@testable import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Which copy of a task owns a turn request is asked on every body pass of
/// the open task's view and of the sidebar. No index serves a lookup by a
/// task's portable ID, so each store read walks the task table. These tests
/// bound how often a pass reads the store, and hold the kept answer to what
/// a fresh read with pending changes would say.
///
/// Counts are bounded by the saves that happened meanwhile, not by a fixed
/// number: the save count is process-wide, and other suites save in parallel.
@Suite("Turn request owner lookups")
@MainActor
struct TaskTurnRequestOwnerLookupTests {
    /// Two copies sharing one portable ID, as an import leaves them, among
    /// unrelated tasks.
    private func store(unrelated: Int = 30) throws -> (ModelContainer, AgentTask, AgentTask) {
        let container = try ModelContainer(
            for: Workspace.self, AgentTask.self, TaskEvent.self, TaskRun.self, TaskTurnRequest.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let id = UUID()
        let original = AgentTask(title: "Original", goal: "Original")
        let copy = AgentTask(title: "Imported", goal: "Imported")
        for task in [original, copy] {
            task.id = id
            context.insert(task)
        }
        for index in 0..<unrelated {
            context.insert(AgentTask(title: "Other \(index)", goal: "Other"))
        }
        try context.save()
        return (container, original, copy)
    }

    private func reads(_ context: ModelContext) -> Int {
        TaskTurnRequestOwnerCandidates.storeReadCount(in: context)
    }

    private func saveCount() throws -> UInt64 {
        try #require(TaskEventOwnership.observedSaveCount)
    }

    private func ids(_ tasks: [AgentTask]) -> Set<PersistentIdentifier> {
        Set(tasks.map(\.persistentModelID))
    }

    /// The kept answer must be the one a fetch with pending changes gives.
    private func expectSameAsFetch(_ taskID: UUID, in context: ModelContext, _ step: Comment) throws {
        let kept = try TaskTurnRequestOwnership.candidates(taskID: taskID, in: context)
        let fetched = try TaskTurnRequestOwnership.fetchedCandidates(taskID: taskID, in: context)
        #expect(ids(kept) == ids(fetched), step)
        #expect(ids(kept.filter { !$0.isDeleted }) == ids(fetched.filter { !$0.isDeleted }), step)
    }

    @Test("Repeated owner lookups read the store once per save")
    func repeatedLookupsReadOncePerSave() throws {
        let (container, original, copy) = try store()
        let context = container.mainContext
        let firstReads = reads(context), firstSaves = try saveCount()
        for _ in 0..<200 {
            let candidates = try TaskTurnRequestOwnership.candidates(taskID: original.id, in: context)
            #expect(ids(candidates) == [original.persistentModelID, copy.persistentModelID])
        }
        let lookups = reads(context) - firstReads
        #expect(lookups >= 1)
        #expect(lookups <= 1 + Int(try saveCount() - firstSaves))

        // A copy another context saves is seen on the next lookup.
        let other = ModelContext(container)
        let third = AgentTask(title: "Third", goal: "Third")
        third.id = original.id
        other.insert(third)
        try other.save()
        let secondReads = reads(context)
        let candidates = try TaskTurnRequestOwnership.candidates(taskID: original.id, in: context)
        #expect(candidates.count == 3)
        #expect(reads(context) == secondReads + 1)
    }

    @Test("The kept answer follows pending and saved changes as a fetch does")
    func keptAnswerMatchesFetch() throws {
        let (container, original, copy) = try store()
        for context in [container.mainContext, ModelContext(container)] {
            context.autosaveEnabled = false
            let mine = try #require(context.model(for: original.persistentModelID) as? AgentTask)
            let theirs = try #require(context.model(for: copy.persistentModelID) as? AgentTask)
            let taskID = original.id
            try expectSameAsFetch(taskID, in: context, "saved copies")

            let unsaved = AgentTask(title: "Unsaved", goal: "Unsaved")
            unsaved.id = taskID
            context.insert(unsaved)
            try expectSameAsFetch(taskID, in: context, "unsaved duplicate")
            context.delete(unsaved)
            try expectSameAsFetch(taskID, in: context, "unsaved duplicate deleted again")

            context.delete(theirs)
            try expectSameAsFetch(taskID, in: context, "pending deletion")
            context.rollback()
            try expectSameAsFetch(taskID, in: context, "rolled back")

            mine.title = "Renamed"
            try expectSameAsFetch(taskID, in: context, "unrelated pending edit")
            context.rollback()

            let elsewhere = ModelContext(container)
            let added = AgentTask(title: "Added elsewhere", goal: "Added")
            added.id = taskID
            elsewhere.insert(added)
            try elsewhere.save()
            try expectSameAsFetch(taskID, in: context, "inserted and saved by another context")
            elsewhere.delete(added)
            try elsewhere.save()
            try expectSameAsFetch(taskID, in: context, "deleted and saved by another context")
        }

        let context = container.mainContext
        context.delete(copy)
        try context.save()
        try expectSameAsFetch(original.id, in: context, "deleted and saved here")
        #expect(try TaskTurnRequestOwnership.candidates(taskID: original.id, in: context).map(\.persistentModelID)
            == [original.persistentModelID])
    }

    @Test("A legacy request keeps its one owner, and two copies still deny it, through kept answers")
    func legacyOwnershipThroughKeptAnswers() throws {
        let (container, original, copy) = try store()
        let context = container.mainContext
        let single = AgentTask(title: "Single", goal: "Single")
        context.insert(single)
        let legacy = TaskTurnRequest(task: single, messageEventID: UUID(), sequence: 1)
        legacy.executionPolicySnapshotJSON = nil
        let ambiguous = TaskTurnRequest(task: original, messageEventID: UUID(), sequence: 1)
        ambiguous.executionPolicySnapshotJSON = nil
        context.insert(legacy)
        context.insert(ambiguous)
        try context.save()
        for _ in 0..<3 {
            #expect(try TaskTurnRequestOwnership.resolve(legacy, in: context)?.persistentModelID == single.persistentModelID)
            #expect(try TaskTurnRequestOwnership.resolve(ambiguous, in: context) == nil)
        }
        // An unsaved second copy makes the legacy request ambiguous at once.
        let unsaved = AgentTask(title: "Unsaved copy", goal: "Single")
        unsaved.id = single.id
        context.insert(unsaved)
        #expect(try TaskTurnRequestOwnership.resolve(legacy, in: context) == nil)
        context.rollback()
        #expect(try TaskTurnRequestOwnership.resolve(legacy, in: context)?.persistentModelID == single.persistentModelID)
        #expect(!copy.isDeleted)
    }

    @Test("A task with no active request asks nothing about owners")
    func noActiveRequestsNoLookup() throws {
        let (container, original, _) = try store()
        let context = container.mainContext
        let done = TaskTurnRequest(task: original, messageEventID: UUID(), sequence: 1, state: .completed)
        context.insert(done)
        try context.save()
        let before = reads(context)
        for _ in 0..<50 {
            #expect(try TaskTurnRequestRepository.activeRequests(for: original, in: context).isEmpty)
        }
        #expect(reads(context) == before)
    }

    /// What one body pass of the open task's view reads about turn requests:
    /// the dock's active requests and the transcript's visible ones.
    @Test("A body pass of an open task reads the store at most once per save")
    func bodyPassReadsOncePerSave() throws {
        let (container, original, copy) = try store()
        let context = container.mainContext
        let messages = (0..<20).map { _ in UUID() }
        for (offset, message) in messages.enumerated() {
            context.insert(TaskTurnRequest(task: copy, messageEventID: message, sequence: offset + 1, state: .completed))
        }
        let waiting = TaskTurnRequest(task: copy, messageEventID: UUID(), sequence: 21, state: .waitingForWorker)
        context.insert(waiting)
        try context.save()
        let firstReads = reads(context), firstSaves = try saveCount()
        let passes = 100
        for _ in 0..<passes {
            let active = try TaskTurnRequestRepository.activeRequests(for: copy, in: context).map(\.snapshot)
            let activity = TaskActivityPresentation.resolve(taskID: copy.id, taskStatus: copy.status, requests: active)
            #expect(activity.kind == .waitingForWorker)
            let visible = try TaskTurnRequestRepository.presentationRequests(
                for: copy, visibleMessageEventIDs: messages, in: context)
            #expect(visible.count == 21)
            #expect(try TaskTurnRequestRepository.activeRequests(for: original, in: context).isEmpty)
        }
        let lookups = reads(context) - firstReads
        #expect(lookups >= 1)
        #expect(lookups <= 1 + Int(try saveCount() - firstSaves),
                "\(lookups) store reads over \(passes) passes")
    }

    private func sourceText(_ path: String) throws -> String {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    @Test("The waiting dock reads the task's activity once per pass")
    func dockReadsActivityOnce() throws {
        let source = try sourceText("Astra/Views/TaskTurnRequestPresentationViews.swift")
        let start = try #require(source.range(of: "var taskTurnWaitingDockPresentation: TaskDecisionDockPresentation? {"))
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let dock = source[start.upperBound..<end.lowerBound]
        #expect(dock.components(separatedBy: "taskActivityPresentation").count - 1 == 1)
    }

    // MARK: - Sidebar

    @Test("The sidebar asks only for the rows its live requests name")
    func sidebarAsksForRequestedRowsOnly() throws {
        let (container, original, copy) = try store(unrelated: 200)
        let context = container.mainContext
        let other = try #require(context.fetch(FetchDescriptor<AgentTask>()).first { $0.id != original.id })
        let request = TaskTurnRequest(task: copy, messageEventID: UUID(), sequence: 1, state: .waitingForWorker)
        let otherRequest = TaskTurnRequest(task: other, messageEventID: UUID(), sequence: 1, state: .running)
        context.insert(request)
        context.insert(otherRequest)
        try context.save()
        let store = SidebarTaskStore()
        store.loadIfNeeded(context: context)
        #expect(store.tasks.count == 202)

        var asked: [Set<UUID>] = []
        let owned = TaskActivityPresentation.requestsByOwner(requests: [request, otherRequest]) { taskIDs in
            asked.append(taskIDs)
            return store.rows(withTaskIDs: taskIDs)
        }
        #expect(asked == [[original.id, other.id]])
        #expect(Set(owned.keys) == [copy.persistentModelID, other.persistentModelID])
        #expect(owned[copy.persistentModelID]?.map(\.id) == [request.id])
        let everyRow = TaskActivityPresentation.requestsByOwner(tasks: store.tasks, requests: [request, otherRequest])
        #expect(Set(everyRow.keys) == Set(owned.keys))
        #expect(everyRow.mapValues { $0.map(\.id) } == owned.mapValues { $0.map(\.id) })

        let none = TaskActivityPresentation.requestsByOwner(requests: []) { _ in
            Issue.record("No request names a task")
            return []
        }
        #expect(none.isEmpty)

        // The sidebar's body asks its store's index, not every held row.
        let sidebar = try sourceText("Astra/Views/TaskSidebarView.swift")
        let body = try #require(sidebar.range(of: "var body: some View {"))
        let bodyText = sidebar[body.upperBound...].prefix(600)
        #expect(bodyText.contains("candidates: taskStore.rows(withTaskIDs:)"))
        #expect(!bodyText.contains("requestsByOwner(tasks:"))
    }

    @Test("The sidebar's task-ID index is built once per snapshot, not per pass")
    func sidebarIndexFollowsSnapshot() throws {
        let (container, original, copy) = try store(unrelated: 50)
        let context = container.mainContext
        let store = SidebarTaskStore()
        store.loadIfNeeded(context: context)
        for _ in 0..<100 {
            #expect(ids(store.rows(withTaskIDs: [original.id])) == [original.persistentModelID, copy.persistentModelID])
        }
        #expect(store.taskIDIndexBuildCountForTesting == 1)
        #expect(store.rows(withTaskIDs: []).isEmpty)

        // A new snapshot is indexed again, once.
        store.replaceSnapshotForTesting(store.tasks.filter { $0 !== copy })
        for _ in 0..<10 {
            #expect(ids(store.rows(withTaskIDs: [original.id])) == [original.persistentModelID])
        }
        #expect(store.taskIDIndexBuildCountForTesting == 2)

        // A row deleted after indexing is no longer answered; rolled back, it is.
        context.autosaveEnabled = false
        context.delete(original)
        #expect(store.rows(withTaskIDs: [original.id]).isEmpty)
        context.rollback()
        #expect(ids(store.rows(withTaskIDs: [original.id])) == [original.persistentModelID])
    }

    @Test("A row not live when indexed is answered once it is live again")
    func sidebarIndexRereadsRowsThatWereNotLive() throws {
        let (container, original, copy) = try store(unrelated: 5)
        let context = container.mainContext
        context.autosaveEnabled = false
        let store = SidebarTaskStore()
        store.loadIfNeeded(context: context)
        context.delete(copy)
        #expect(ids(store.rows(withTaskIDs: [original.id])) == [original.persistentModelID])
        context.rollback()
        #expect(ids(store.rows(withTaskIDs: [original.id])) == [original.persistentModelID, copy.persistentModelID])
        #expect(store.taskIDIndexBuildCountForTesting == 1)
    }
}
