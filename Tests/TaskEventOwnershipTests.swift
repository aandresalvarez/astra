import Foundation
import Observation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// Schema V22 took the `events` list off the task. These pin what the list
/// used to guarantee and `TaskEventOwnership` now does.
@Suite("A task's events without a stored list")
@MainActor
struct TaskEventOwnershipTests {
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func storedEventCount(_ context: ModelContext) throws -> Int {
        try ModelContext(context.container).fetchCount(FetchDescriptor<TaskEvent>())
    }

    private func storedTask(_ context: ModelContext, title: String = "Task") throws -> AgentTask {
        let task = AgentTask(title: title, goal: "Goal")
        context.insert(task)
        try context.save()
        return task
    }

    // MARK: - Reading

    @Test("An inserted event is in the history before and after the save")
    func insertedEventIsInTheHistory() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        let event = TaskEvent(task: task, type: "user.message", payload: "hello")
        context.insert(event)

        #expect(task.events.map(\.id) == [event.id])
        #expect(TaskHistoryRead.events(for: task, ofTypes: ["user.message"]).map(\.id) == [event.id])
        #expect(TaskHistoryRead.unsavedEvents(for: task).map(\.id) == [event.id])

        try context.save()
        #expect(task.events.map(\.id) == [event.id])
        #expect(TaskHistoryRead.unsavedEvents(for: task).isEmpty)
        #expect(try storedEventCount(context) == 1)
    }

    @Test("An event nobody else holds is read back after its save")
    func unreferencedEventIsReadBackAfterItsSave() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "system.info", payload: "first"))
        try context.save()
        #expect(task.events.map(\.payload) == ["first"])

        // The context does not keep a saved row alive; the next read has to
        // find these again by identifier.
        for index in 0..<3 {
            context.insert(TaskEvent(task: task, type: "system.info", payload: "later \(index)"))
            try context.save()
        }
        #expect(task.events.map(\.payload) == ["first", "later 0", "later 1", "later 2"])
    }

    @Test("An event that was never inserted is not part of the history")
    func uninsertedEventIsNotInTheHistory() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        _ = TaskEvent(task: task, type: "user.message", payload: "never inserted")

        #expect(task.events.isEmpty)
        try context.save()
        #expect(try storedEventCount(context) == 0)
    }

    @Test("A deleted event leaves the history at once, saved or not")
    func deletedEventLeavesTheHistory() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        let saved = TaskEvent(task: task, type: "system.info", payload: "saved")
        context.insert(saved)
        try context.save()
        let pending = TaskEvent(task: task, type: "system.info", payload: "pending")
        context.insert(pending)
        #expect(task.events.count == 2)

        context.delete(pending)
        #expect(task.events.map(\.id) == [saved.id])
        context.delete(saved)
        #expect(task.events.isEmpty)
        context.rollback()
        #expect(task.events.map(\.id) == [saved.id])
    }

    @Test("Two tasks that share a UUID keep separate histories")
    func tasksSharingAUUIDKeepSeparateHistories() throws {
        let context = try makeContext()
        let first = try storedTask(context, title: "First")
        let second = try storedTask(context, title: "Imported copy")
        second.id = first.id
        context.insert(TaskEvent(task: first, type: "user.message", payload: "first"))
        context.insert(TaskEvent(task: second, type: "user.message", payload: "second"))
        try context.save()

        #expect(first.events.map(\.payload) == ["first"])
        #expect(second.events.map(\.payload) == ["second"])
    }

    @Test("Reading the history is told when an event is made for the task")
    func historyReadersAreToldWhenItGrows() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        final class Flag: @unchecked Sendable { var raised = false }
        let changed = Flag()
        withObservationTracking {
            _ = task.events
        } onChange: {
            changed.raised = true
        }
        context.insert(TaskEvent(task: task, type: "user.message", payload: "new"))
        #expect(changed.raised)
    }

    // MARK: - Deleting

    @Test("Deleting a task deletes its events and no other task's")
    func deletingATaskDeletesItsEvents() throws {
        let context = try makeContext()
        let doomed = try storedTask(context, title: "Doomed")
        let kept = try storedTask(context, title: "Kept")
        for index in 0..<3 { context.insert(TaskEvent(task: doomed, type: "system.info", payload: "\(index)")) }
        context.insert(TaskEvent(task: kept, type: "system.info", payload: "kept"))
        try context.save()
        // One more that the store has not seen yet.
        context.insert(TaskEvent(task: doomed, type: "system.info", payload: "unsaved"))

        context.delete(doomed)
        try context.save()

        let left = try ModelContext(context.container).fetch(FetchDescriptor<TaskEvent>())
        #expect(left.map(\.payload) == ["kept"])
        #expect(left.first?.task?.id == kept.id)
    }

    @Test("Deleting a workspace deletes the events of its tasks")
    func deletingAWorkspaceDeletesItsTasksEvents() throws {
        let context = try makeContext()
        let workspace = Workspace(name: "Doomed", primaryPath: "/tmp/task-event-ownership-doomed")
        context.insert(workspace)
        let inside = AgentTask(title: "Inside", goal: "Goal", workspace: workspace)
        context.insert(inside)
        let outside = try storedTask(context, title: "Outside")
        context.insert(TaskEvent(task: inside, type: "system.info", payload: "inside"))
        context.insert(TaskEvent(task: outside, type: "system.info", payload: "outside"))
        try context.save()

        context.delete(workspace)
        try context.save()

        let fresh = ModelContext(context.container)
        #expect(try fresh.fetch(FetchDescriptor<TaskEvent>()).map(\.payload) == ["outside"])
        #expect(try fresh.fetchCount(FetchDescriptor<AgentTask>()) == 1)
    }

    @Test("A task inserted and deleted before a save takes its unsaved events with it")
    func unsavedTaskTakesItsEventsWithIt() throws {
        let context = try makeContext()
        let draft = AgentTask(title: "Draft", goal: "Goal")
        context.insert(draft)
        context.insert(TaskEvent(task: draft, type: "user.message", payload: "draft message"))

        context.delete(draft)
        // Without the rule this save stores a blank task again through the
        // event that points at it, and fails validation.
        try context.save()

        let fresh = ModelContext(context.container)
        #expect(try fresh.fetchCount(FetchDescriptor<AgentTask>()) == 0)
        #expect(try fresh.fetchCount(FetchDescriptor<TaskEvent>()) == 0)
    }

    @Test("Rolling back a task deletion keeps the task and its events")
    func rollingBackATaskDeletionKeepsItsEvents() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "system.info", payload: "kept"))
        try context.save()

        context.delete(task)
        context.rollback()
        try context.save()

        #expect(task.events.map(\.payload) == ["kept"])
        #expect(try storedEventCount(context) == 1)
    }

    @Test("Deleting through the owner marks the events before any save, and a rollback restores them")
    func explicitDeletionNeedsNoSaveNotification() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        for index in 0..<3 { context.insert(TaskEvent(task: task, type: "system.info", payload: "saved \(index)")) }
        try context.save()
        context.insert(TaskEvent(task: task, type: "system.info", payload: "unsaved"))

        TaskEventOwnership.delete(task, in: context)

        // Nothing has been saved, so no save notification took part.
        #expect(task.isDeleted)
        #expect(context.deletedModelsArray.compactMap { $0 as? TaskEvent }.count == 4)
        #expect(TaskHistoryRead.events(for: task, ofTypes: ["system.info"]).isEmpty)

        // What a failed save followed by its undo leaves behind.
        context.rollback()
        #expect(!task.isDeleted)
        #expect(task.events.map(\.payload).sorted() == ["saved 0", "saved 1", "saved 2"])
        try context.save()
        #expect(try storedEventCount(context) == 3)
    }

    @Test("Deleting a workspace through the owner marks its tasks' events before any save")
    func explicitWorkspaceDeletionMarksEvents() throws {
        let context = try makeContext()
        let workspace = Workspace(name: "Doomed", primaryPath: "/tmp/task-event-ownership-explicit")
        context.insert(workspace)
        let tasks = (0..<2).map { index -> AgentTask in
            let task = AgentTask(title: "Inside \(index)", goal: "Goal", workspace: workspace)
            context.insert(task)
            context.insert(TaskEvent(task: task, type: "system.info", payload: "inside \(index)"))
            return task
        }
        let outside = try storedTask(context, title: "Outside")
        context.insert(TaskEvent(task: outside, type: "system.info", payload: "outside"))
        try context.save()

        TaskEventOwnership.delete(workspace, in: context)

        #expect(context.deletedModelsArray.compactMap { $0 as? TaskEvent }.map(\.payload).sorted() == ["inside 0", "inside 1"])
        try context.save()
        let fresh = ModelContext(context.container)
        #expect(try fresh.fetch(FetchDescriptor<TaskEvent>()).map(\.payload) == ["outside"])
        #expect(tasks.count == 2)
    }

    @Test("An event that reaches a deleted task before the save goes with it")
    func lateEventsGoWithTheTask() throws {
        let context = try makeContext()
        let workspace = Workspace(name: "Study", primaryPath: "/tmp/example")
        context.insert(workspace)
        let task = AgentTask(title: "Task", goal: "Goal", workspace: workspace)
        let other = AgentTask(title: "Other", goal: "Goal")
        [task, other].forEach(context.insert)
        let moved = TaskEvent(task: other, type: "system.info", payload: "moved")
        let kept = TaskEvent(task: other, type: "system.info", payload: "kept")
        let left = TaskEvent(task: task, type: "system.info", payload: "left")
        [TaskEvent(task: task, type: "user.message", payload: "hello"), moved, kept, left].forEach(context.insert)
        try context.save()

        // Moved, one each way, and not saved. Then one that another context stores.
        moved.task = task
        left.task = other
        #expect(TaskEventOwnership.delete(workspace, in: context))
        let elsewhere = ModelContext(context.container)
        let twin = try #require(elsewhere.model(for: task.persistentModelID) as? AgentTask)
        elsewhere.insert(TaskEvent(task: twin, type: "system.info", payload: "late"))
        try elsewhere.save()
        try context.save()

        let stored = try ModelContext(context.container).fetch(FetchDescriptor<TaskEvent>())
        #expect(Set(stored.map(\.payload)) == ["kept", "left"])
        #expect(stored.allSatisfy { $0.task?.title == "Other" })
    }

    @Test("The save rules run again after an undone deletion without losing anything")
    func rulesAppliedThenUndone() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "system.info", payload: "kept"))
        try context.save()

        // A deletion that reached the save, which then failed and was undone.
        context.delete(task)
        TaskEventOwnership.settle(context)
        #expect(context.deletedModelsArray.compactMap { $0 as? TaskEvent }.count == 1)
        context.rollback()

        try context.save()
        #expect(task.events.map(\.payload) == ["kept"])
        #expect(try storedEventCount(context) == 1)
    }

    @Test("Undoing the deletion of a new task keeps the events it was built with")
    func undoneDeletionKeepsDetachedEvents() throws {
        let context = try makeContext()
        let task = AgentTask(title: "Built first", goal: "Goal")
        task.events = [TaskEvent(task: task, type: "user.message", payload: "one")]
        context.insert(task)

        #expect(TaskEventOwnership.delete(task, in: context))
        context.rollback()

        #expect(task.events.map(\.payload) == ["one"])
        context.insert(task)
        try context.save()
        #expect(try storedEventCount(context) == 1)
    }

    @Test("A history read twice with no save in between is the same, and a save in another context shows")
    func keptRowsFollowSaves() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "system.info", payload: "first"))
        try context.save()
        #expect(task.events.map(\.payload) == ["first"])
        #expect(task.events.map(\.payload) == ["first"])

        let other = ModelContext(context.container)
        let twin = try #require(other.model(for: task.persistentModelID) as? AgentTask)
        other.insert(TaskEvent(task: twin, type: "system.info", payload: "from another context"))
        try other.save()
        #expect(task.events.map(\.payload) == ["first", "from another context"])

        let theirs = try other.fetch(FetchDescriptor<TaskEvent>())
        theirs.filter { $0.payload == "first" }.forEach(other.delete)
        try other.save()
        #expect(task.events.map(\.payload) == ["from another context"])
    }

    @Test("A checked read answers what a plain read does when the store can be read")
    func checkedRecordsMatchRecords() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "user.message", payload: "saved"))
        try context.save()
        context.insert(TaskEvent(task: task, type: "user.message", payload: "unsaved"))
        context.insert(TaskEvent(task: task, type: "system.info", payload: "other type"))

        let checked = try TaskHistoryRead.checkedRecords(for: task, ofTypes: ["user.message"])
        #expect(checked.map(\.id) == TaskHistoryRead.records(for: task, ofTypes: ["user.message"]).map(\.id))
        #expect(Set(checked.map(\.payload)) == ["saved", "unsaved"])
    }

    @Test("A refused deletion step ends the deletion workflow before anything is saved")
    func refusedDeletionStopsTheWorkflow() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "system.info", payload: "kept"))
        try context.save()
        var persisted = false

        let result = TaskWorktreeService.saveDeletionThenDiscard(
            [], workspace: nil, modelContext: context, resourceQueue: nil,
            delete: {
                context.insert(TaskEvent(task: task, type: "system.info", payload: "pending"))
                throw TaskEventOwnership.EventsUnreadable()
            },
            persist: { _, _ in persisted = true; return true }
        )

        #expect(!result.persisted)
        #expect(!persisted)
        #expect(!task.isDeleted)
        #expect(!context.hasChanges)
        #expect(task.events.map(\.payload) == ["kept"])
    }

    @Test("A new task's first save rolled back keeps the events it was built with")
    func rolledBackFirstSaveKeepsDetachedEvents() throws {
        let context = try makeContext()
        let task = AgentTask(title: "Built first", goal: "Goal")
        task.events = [TaskEvent(task: task, type: "user.message", payload: "one")]
        context.insert(task)
        // A read stages the events into the context, as a save would.
        #expect(task.events.map(\.payload) == ["one"])

        context.rollback()
        #expect(task.modelContext == nil)
        #expect(task.events.map(\.payload) == ["one"])

        context.insert(task)
        try context.save()
        #expect(try storedEventCount(context) == 1)
        #expect(task.detachedEvents.isEmpty)
        #expect(task.events.map(\.payload) == ["one"])
    }

    @Test("A mark answers the events added since it, saved or not")
    func markAnswersAddedEvents() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        context.insert(TaskEvent(task: task, type: "system.info", payload: "before"))
        try context.save()
        let mark = TaskHistoryRead.Mark(task)

        context.insert(TaskEvent(task: task, type: "system.info", payload: "saved after"))
        try context.save()
        context.insert(TaskEvent(task: task, type: "system.info", payload: "unsaved after"))

        #expect(Set(mark.added(to: task).map(\.payload)) == ["saved after", "unsaved after"])
    }

    @Test("Whether a task has history counts unsaved events and tasks without a context")
    func hasEventsCountsEveryKind() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        #expect(!TaskHistoryRead.hasEvents(for: task))
        let event = TaskEvent(task: task, type: "user.message", payload: "unsaved")
        context.insert(event)
        #expect(TaskHistoryRead.hasEvents(for: task))
        context.delete(event)
        #expect(!TaskHistoryRead.hasEvents(for: task))

        let loose = AgentTask(title: "Loose", goal: "Goal")
        #expect(!TaskHistoryRead.hasEvents(for: loose))
        loose.events = [TaskEvent(task: loose, type: "user.message", payload: "in memory")]
        #expect(TaskHistoryRead.hasEvents(for: loose))
    }

    // MARK: - A task with no model context

    @Test("A task with no model context keeps its events in memory")
    func unmanagedTaskKeepsEventsInMemory() throws {
        let task = AgentTask(title: "Launch copy", goal: "Goal")
        let first = TaskEvent(task: task, type: "user.message", payload: "one")
        task.events = [first]
        task.events.append(TaskEvent(task: task, type: "agent.response", payload: "two"))

        #expect(task.events.map(\.payload) == ["one", "two"])
        #expect(TaskHistoryRead.events(for: task, ofTypes: ["agent.response"]).map(\.payload) == ["two"])
        #expect(task.modelContext == nil)
        #expect(first.modelContext == nil)

        task.events = []
        #expect(task.events.isEmpty)
    }

    @Test("A launch copy whose history could not be read launches at Review, not at a default")
    func unreadableLaunchCopyLaunchesAtReview() throws {
        let copy = AgentTask(title: "Launch copy", goal: "Goal")
        copy.launchHistoryUnreadable = true

        #expect(throws: TaskEventOwnership.EventsUnreadable.self) {
            try TaskHistoryRead.checkedRecords(for: copy, ofTypes: [TaskPolicyStore.selectedPolicyEventType])
        }
        let resolution = TaskPolicyStore.resolve(
            for: copy, globalDefaultLevel: .autonomous,
            fallbackPermissionPolicy: .autonomous, executionPolicy: .default)
        #expect(resolution.level == .review)
        // A copy of that copy is unreadable too, not an empty history.
        #expect(DetachedLaunchHistory.launchRules.events(of: copy) == nil)
        #expect(DetachedLaunchHistory.everything.events(of: copy) == nil)
    }

    @Test("Events the caller inserted itself leave the task's in-memory list once saved")
    func callerInsertedDetachedEventsAreReleasedOnSave() throws {
        let context = try makeContext()
        let task = AgentTask(title: "New", goal: "Goal")
        let events = (0..<3).map { TaskEvent(task: task, type: "user.message", payload: "\($0)") }
        task.events = events
        context.insert(task)
        events.forEach(context.insert)
        try context.save()

        #expect(task.detachedEvents.isEmpty)
        #expect(Set(task.events.map(\.payload)) == ["0", "1", "2"])
    }

    @Test("A fork stops, before building anything, when its source's history cannot be read")
    func forkStopsOnUnreadableHistory() throws {
        let context = try makeContext()
        let source = AgentTask(title: "Source", goal: "Goal")
        source.launchHistoryUnreadable = true
        let run = TaskRun(task: source)
        run.status = .completed
        source.runs = [run]
        let taskCount = try context.fetchCount(FetchDescriptor<AgentTask>())

        #expect(throws: AgentTaskForkError.sourceHistoryUnreadable) {
            try AgentTaskForkService.fork(from: source, upToRun: run, in: context)
        }
        #expect(try context.fetchCount(FetchDescriptor<AgentTask>()) == taskCount)
    }

    @Test("A launch copy of a task inserted but not saved keeps the events attached before the insert")
    func launchCopyKeepsEventsAttachedBeforeInsert() throws {
        let context = try makeContext()
        let task = AgentTask(title: "New", goal: "Goal")
        task.events = [
            TaskEvent(task: task, type: TaskPolicyStore.selectedPolicyEventType, payload: "restricted"),
            TaskEvent(task: task, type: "user.message", payload: "first request"),
        ]
        context.insert(task)

        let copied = try #require(DetachedLaunchHistory.launchRules.events(of: task))
        #expect(Set(copied.map(\.payload)) == ["restricted", "first request"])
    }

    @Test("a source-event lookup tells an unreadable history from a missing event")
    func checkedRecordThrowsOnUnreadableHistory() throws {
        let task = AgentTask(title: "Task", goal: "Goal")
        let event = TaskEvent(task: task, type: TaskEventTypes.Conversation.userMessage.rawValue, payload: "hi")
        task.events = [event]
        #expect(try TaskHistoryRead.checkedRecord(id: event.id, in: task)?.id == event.id)
        #expect(try TaskHistoryRead.checkedRecord(id: UUID(), in: task) == nil)
        task.launchHistoryUnreadable = true
        #expect(throws: TaskEventOwnership.EventsUnreadable.self) {
            try TaskHistoryRead.checkedRecord(id: event.id, in: task)
        }
    }

    @Test("A legacy request is left without an owner while its task's history cannot be read")
    func legacyOwnerNeedsReadableHistory() throws {
        let task = AgentTask(title: "Legacy", goal: "Goal")
        task.launchHistoryUnreadable = true
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1)
        request.executionPolicySnapshotJSON = nil
        var resolver = TaskTurnRequestOwnership.Resolver(candidates: [task])

        #expect(resolver.resolve(request) == nil)
        #expect(throws: TaskEventOwnership.EventsUnreadable.self) { try resolver.checkedResolve(request) }
        // Not settled by the failed read: asked again once it can be read.
        task.launchHistoryUnreadable = false
        #expect(resolver.resolve(request) === task)
    }

    @Test("Taking an event out of a task with no context clears its owner")
    func removingFromAnUnmanagedTaskClearsTheOwner() {
        let task = AgentTask(title: "Launch copy", goal: "Goal")
        let kept = TaskEvent(task: task, type: "user.message", payload: "kept")
        let removed = TaskEvent(task: task, type: "user.message", payload: "removed")
        task.events = [kept, removed]

        task.events.removeAll { $0 === removed }

        #expect(removed.task == nil)
        #expect(kept.task === task)
        #expect(task.events.map(\.payload) == ["kept"])
    }

    @Test("An event moved to another task before either is stored stays with the new one")
    func movedDetachedEventStaysMoved() throws {
        let context = try makeContext()
        let first = AgentTask(title: "First", goal: "Goal")
        let second = AgentTask(title: "Second", goal: "Goal")
        let event = TaskEvent(task: first, type: "user.message", payload: "moved")
        first.events = [event]
        second.events = [event]

        #expect(first.events.isEmpty)
        context.insert(first)
        context.insert(second)
        try context.save()

        #expect(event.task === second)
        #expect(first.events.isEmpty)
        #expect(second.events.map(\.payload) == ["moved"])
        #expect(try storedEventCount(context) == 1)
    }

    @Test("Events attached before the task is stored are read as soon as it is inserted")
    func detachedEventsAreReadOnceInserted() throws {
        let context = try makeContext()
        let task = AgentTask(title: "Built first", goal: "Goal")
        task.events = [
            TaskEvent(task: task, type: "user.message", payload: "one"),
            TaskEvent(task: task, type: "agent.response", payload: "two")
        ]
        context.insert(task)

        #expect(Set(task.events.map(\.payload)) == ["one", "two"])
        #expect(TaskHistoryRead.events(for: task, ofTypes: ["user.message"]).map(\.payload) == ["one"])
        try context.save()
        #expect(try storedEventCount(context) == 2)
    }

    @Test("Events attached before the task is stored are saved with it, even if nothing read them")
    func detachedEventsAreSavedWithTheTask() throws {
        let context = try makeContext()
        let task = AgentTask(title: "Built first", goal: "Goal")
        task.events.append(TaskEvent(task: task, type: "user.message", payload: "one"))
        context.insert(task)
        try context.save()

        let fresh = ModelContext(context.container)
        let stored = try fresh.fetch(FetchDescriptor<TaskEvent>())
        #expect(stored.map(\.payload) == ["one"])
        #expect(stored.first?.task?.id == task.id)
    }

    // MARK: - Writing through the list

    @Test("Appending to a stored task's history inserts the event")
    func appendingInsertsTheEvent() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        let event = TaskEvent(task: task, type: "user.message", payload: "appended")
        task.events.append(event)

        #expect(event.modelContext != nil)
        try context.save()
        #expect(try storedEventCount(context) == 1)
    }

    @Test("Taking an event out of a stored task's history clears its owner and keeps the row")
    func removingClearsTheOwner() throws {
        let context = try makeContext()
        let task = try storedTask(context)
        let kept = TaskEvent(task: task, type: "user.message", payload: "kept")
        let removed = TaskEvent(task: task, type: "user.message", payload: "removed")
        context.insert(kept)
        context.insert(removed)
        try context.save()

        task.events.removeAll { $0.id == removed.id }

        #expect(removed.task == nil)
        #expect(!removed.isDeleted)
        #expect(task.events.map(\.id) == [kept.id])
        try context.save()
        #expect(try storedEventCount(context) == 2)
    }
}

/// SwiftData models must not outlive their container; a suite that drops one
/// early traps a later suite in the same process.
@MainActor private var retained: [ModelContainer] = []

/// `AgentTask.events` keeps the stored rows between reads and checks them
/// against the store. A plain fetch is the reference it must always match.
@Suite("A task's whole history matches a plain fetch")
@MainActor
struct TaskWholeHistoryReferenceTests {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func reference(_ task: AgentTask, _ context: ModelContext) throws -> [UUID] {
        let owner = task.persistentModelID
        return try context.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.task?.persistentModelID == owner }))
            .filter { !$0.isDeleted }.map(\.id).sorted { $0.uuidString < $1.uuidString }
    }

    @Test("Through inserts, deletes, moves, saves, rollbacks and another context's saves",
          arguments: [UInt64(1), 7, 2026, 77_000])
    func historyMatchesAPlainFetch(seed: UInt64) throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let other = ModelContext(container)
        other.autosaveEnabled = false
        let tasks = (0..<2).map { index -> AgentTask in
            let task = AgentTask(title: "Task \(index)", goal: "Goal")
            context.insert(task)
            return task
        }
        try context.save()
        var random = Generator(state: seed)

        for step in 0..<400 {
            let task = tasks[Int.random(in: 0..<2, using: &random)]
            let mine = task.events
            switch Int.random(in: 0..<12, using: &random) {
            case 0...4:
                context.insert(TaskEvent(task: task, type: "system.info", payload: "step \(step)"))
            case 5:
                if let victim = mine.randomElement(using: &random) { context.delete(victim) }
            case 6:
                // Moved to the other task, or out of any task.
                if let moved = mine.randomElement(using: &random) {
                    moved.task = Bool.random(using: &random) ? tasks.first { $0 !== task } : nil
                }
            case 7:
                if let edited = mine.randomElement(using: &random) { edited.payload = "edited at \(step)" }
            case 8, 9:
                try context.save()
            case 10:
                context.rollback()
            default:
                // Saved by another context, as a background writer would:
                // a new row, or one of the stored rows gone.
                guard !context.hasChanges, task.persistentModelID.storeIdentifier != nil,
                      let twin = other.model(for: task.persistentModelID) as? AgentTask else { break }
                let owner = twin.persistentModelID
                let theirs = try other.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.task?.persistentModelID == owner }))
                if Bool.random(using: &random), let victim = theirs.randomElement(using: &random) {
                    other.delete(victim)
                } else {
                    other.insert(TaskEvent(task: twin, type: "system.info", payload: "other \(step)"))
                }
                try other.save()
            }
            for task in tasks {
                let read = task.events
                #expect(Set(read.map(ObjectIdentifier.init)).count == read.count, "step \(step): a row is listed twice")
                #expect(
                    read.map(\.id).sorted { $0.uuidString < $1.uuidString } == (try reference(task, context)),
                    "step \(step), seed \(seed)"
                )
            }
        }
    }

    @Test("Stored rows come first; unsaved ones follow in the order they were made")
    func storedRowsFirstThenUnsavedAsMade() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let task = AgentTask(title: "Task", goal: "Goal")
        context.insert(task)
        try context.save()
        for index in 0..<5 {
            context.insert(TaskEvent(task: task, type: "system.info", payload: "saved \(index)"))
            try context.save()
        }
        // Timestamps run backwards and two are equal: an import or a fork
        // assigns them. The order is still the order of creation.
        let made = (0..<4).map { index -> TaskEvent in
            let event = TaskEvent(task: task, type: "system.info", payload: "unsaved \(index)")
            event.timestamp = Date(timeIntervalSince1970: Double(100 - index / 2))
            return event
        }
        for event in made.reversed() { context.insert(event) }

        #expect(task.events.map(\.payload) == (0..<5).map { "saved \($0)" } + (0..<4).map { "unsaved \($0)" })
        try context.save()
        #expect(task.events.prefix(5).map(\.payload) == (0..<5).map { "saved \($0)" })
        #expect(Set(task.events.suffix(4).map(\.payload)) == Set((0..<4).map { "unsaved \($0)" }))
    }

    @Test("Reading more tasks than are kept in memory still answers each one right")
    func manyTasksReadInTurn() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let tasks = (0..<20).map { index -> AgentTask in
            let task = AgentTask(title: "Task \(index)", goal: "Goal")
            context.insert(task)
            for event in 0...index { context.insert(TaskEvent(task: task, type: "system.info", payload: "\(index)-\(event)")) }
            return task
        }
        try context.save()

        for round in 0..<3 {
            for (index, task) in tasks.enumerated() {
                #expect(task.events.count == index + 1 + round)
                #expect(task.events.allSatisfy { $0.payload.hasPrefix("\(index)-") })
                context.insert(TaskEvent(task: task, type: "system.info", payload: "\(index)-round \(round)"))
            }
            try context.save()
        }
    }
}

/// A fetch that leaves out pending changes, run on the context that holds
/// them, writes the stored values back over the rows it returns and over the
/// runs it prefetches, and the next save then stores the old values. Reading
/// a task's history must leave its context's unsaved edits as they are,
/// whichever way the read goes to the store.
@Suite("Reading a task's history keeps its context's unsaved edits")
@MainActor
struct TaskHistoryUnsavedEditsTests {
    private struct Stored {
        let context: ModelContext
        let task: AgentTask
        let events: [TaskEvent]
        let first: TaskRun
        let second: TaskRun
    }

    private static let redacted = "token [REDACTED]"
    private static let moved = Date(timeIntervalSince1970: 1_000)

    /// A saved task with three saved events of the first of its two saved
    /// runs, and `filler` more. Nothing has read its history yet. Above 64
    /// rows a first read fetches them all instead of one by one.
    private func stored(filler: Int = 0) throws -> Stored {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let task = AgentTask(title: "Task", goal: "Goal")
        context.insert(task)
        let first = TaskRun(task: task)
        let second = TaskRun(task: task)
        context.insert(first)
        context.insert(second)
        let events = (0..<3).map { TaskEvent(task: task, type: "agent.response", payload: "token sk-\($0)", run: first) }
        for event in events { context.insert(event) }
        for index in 0..<filler { context.insert(TaskEvent(task: task, type: "system.info", payload: "filler \(index)")) }
        try context.save()
        return Stored(context: context, task: task, events: events, first: first, second: second)
    }

    /// What services do to saved rows: redact a payload, link an event to
    /// another run, move a timestamp, finish a run.
    private nonisolated static func edit(_ events: [TaskEvent], first: TaskRun, second: TaskRun) {
        events[0].payload = redacted
        events[1].run = second
        events[2].timestamp = moved
        first.status = .completed
    }

    /// The edits `edit` made that the objects no longer show.
    private nonisolated static func lost(_ events: [TaskEvent], first: TaskRun, second: TaskRun) -> [String] {
        var lost: [String] = []
        if events[0].payload != redacted { lost.append("payload") }
        if events[1].run !== second { lost.append("run link") }
        if events[2].timestamp != moved { lost.append("timestamp") }
        if first.status != .completed { lost.append("run status") }
        return lost
    }

    /// The edits a fresh context does not read back from the store.
    private func lostInStore(_ stored: Stored) throws -> [String] {
        let fresh = ModelContext(stored.context.container)
        let ids = stored.events.map(\.id)
        let rows = try fresh.fetch(FetchDescriptor<TaskEvent>(predicate: #Predicate { ids.contains($0.id) }))
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let runID = stored.first.id
        let run = try fresh.fetch(FetchDescriptor<TaskRun>(predicate: #Predicate { $0.id == runID })).first
        var lost: [String] = []
        if byID[ids[0]]?.payload != Self.redacted { lost.append("payload") }
        if byID[ids[1]]?.run?.id != stored.second.id { lost.append("run link") }
        if byID[ids[2]]?.timestamp != Self.moved { lost.append("timestamp") }
        if run?.status != .completed { lost.append("run status") }
        return lost
    }

    @Test("The first read of a long task's history keeps edits made to its saved rows")
    func firstRead() throws {
        let stored = try stored(filler: 80)
        Self.edit(stored.events, first: stored.first, second: stored.second)

        #expect(stored.task.events.count == 83)
        #expect(Self.lost(stored.events, first: stored.first, second: stored.second).isEmpty)
        try stored.context.save()
        #expect(try lostInStore(stored).isEmpty)
    }

    @Test("A read that catches up with many rows saved by another context keeps the edits")
    func catchUpRead() throws {
        let stored = try stored()
        #expect(stored.task.events.count == 3)
        let other = ModelContext(stored.context.container)
        let twin = try #require(other.model(for: stored.task.persistentModelID) as? AgentTask)
        for index in 0..<80 { other.insert(TaskEvent(task: twin, type: "system.info", payload: "other \(index)")) }
        try other.save()
        Self.edit(stored.events, first: stored.first, second: stored.second)

        #expect(stored.task.events.count == 83)
        #expect(Self.lost(stored.events, first: stored.first, second: stored.second).isEmpty)
        try stored.context.save()
        #expect(try lostInStore(stored).isEmpty)
    }

    @Test("A read off the main thread keeps the edits of its own context")
    func readOffTheMainThread() async throws {
        let stored = try stored()
        let container = stored.context.container
        let owner = stored.task.persistentModelID
        let eventIDs = stored.events.map(\.persistentModelID)
        let runIDs = (stored.first.persistentModelID, stored.second.persistentModelID)

        let lost = try await Task.detached { () throws -> [String] in
            // A detached task does not carry the test, so it reports
            // instead of expecting.
            guard !Thread.isMainThread else { return ["main thread"] }
            let context = ModelContext(container)
            context.autosaveEnabled = false
            guard let task = context.model(for: owner) as? AgentTask,
                  let first = context.model(for: runIDs.0) as? TaskRun,
                  let second = context.model(for: runIDs.1) as? TaskRun else { return ["models"] }
            let events = eventIDs.compactMap { context.model(for: $0) as? TaskEvent }
            guard events.count == 3 else { return ["events"] }
            Self.edit(events, first: first, second: second)
            guard task.events.count == 3 else { return ["history"] }
            let lost = Self.lost(events, first: first, second: second)
            try context.save()
            return lost
        }.value

        #expect(lost.isEmpty)
        #expect(try lostInStore(stored).isEmpty)
    }

    @Test("A long first read is the store's rows in its order, with the unsaved changes applied once")
    func pendingChangesAppliedOnce() throws {
        let stored = try stored(filler: 80)
        let owner = stored.task.persistentModelID
        let storeOrder = try ModelContext(stored.context.container).fetchIdentifiers(
            FetchDescriptor<TaskEvent>(predicate: #Predicate { $0.task?.persistentModelID == owner }))
        let added = TaskEvent(task: stored.task, type: "system.info", payload: "unsaved")
        stored.context.insert(added)
        let deleted = stored.events[2]
        stored.context.delete(deleted)
        Self.edit(Array(stored.events.prefix(2)) + [added], first: stored.first, second: stored.second)

        let read = stored.task.events
        #expect(read.dropLast().map(\.persistentModelID) == storeOrder.filter { $0 != deleted.persistentModelID })
        #expect(read.last === added)
        #expect(Self.lost(Array(stored.events.prefix(2)) + [added], first: stored.first, second: stored.second).isEmpty)
    }
}
