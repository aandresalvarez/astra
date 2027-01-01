import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Closing many tasks")
@MainActor
struct KanbanBoardCloseAllTests {
    private let store: ModelContainer
    private let workspace: Workspace
    private let coordinator: TaskLifecycleCoordinator

    init() throws {
        store = try ModelContainer(
            for: ASTRASchema.current,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        store.mainContext.autosaveEnabled = false
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-close-all-\(UUID())").path
        workspace = Workspace(name: "Sample", primaryPath: folder)
        store.mainContext.insert(workspace)
        coordinator = TaskLifecycleCoordinator(modelContext: store.mainContext, taskQueue: TaskQueue())
    }

    private func makeTask(_ title: String, isDone: Bool = false) -> AgentTask {
        let task = AgentTask(title: title, goal: "goal", workspace: workspace)
        store.mainContext.insert(task)
        task.status = .completed
        task.completedAt = .distantPast
        task.isDone = isDone
        return task
    }

    private func makeRoutine(continuing task: AgentTask) -> TaskSchedule {
        let schedule = TaskSchedule(name: "Routine", goal: "goal", workspace: workspace)
        schedule.resultMode = .sameThread
        schedule.sourceTaskID = task.id
        store.mainContext.insert(schedule)
        return schedule
    }

    @Test("Closing has the same effects for each task as closing one, and is saved")
    func closes() throws {
        let tasks = (0..<3).map { makeTask("\($0)") }
        tasks[0].unreadAt = .distantPast
        tasks.forEach { $0.updatedAt = .distantPast }
        try store.mainContext.save()

        let closed = coordinator.setDoneState(tasks, to: true)
        #expect(closed.map(\.title) == ["0", "1", "2"])
        #expect(tasks.allSatisfy { $0.isDone && $0.unreadAt == nil && $0.updatedAt > .distantPast })
        #expect(tasks.allSatisfy { $0.completedAt == .distantPast })
        #expect(!store.mainContext.hasChanges)
    }

    @Test("A task that an active routine continues stays open, and its routine stays active")
    func routineStays() throws {
        let continued = makeTask("continued")
        let paused = makeTask("paused")
        let free = makeTask("free")
        let active = makeRoutine(continuing: continued)
        makeRoutine(continuing: paused).isEnabled = false
        try store.mainContext.save()

        let asked = [continued, paused, free]
        let closed = coordinator.setDoneState(asked, to: true)
        #expect(closed.map(\.title) == ["paused", "free"])
        #expect(!continued.isDone)
        #expect(active.isEnabled)
        #expect(KanbanCloseNote(closed: closed, of: asked).stayed == 1)
    }

    @Test("Undo opens again exactly what this closed")
    func undo() throws {
        let tasks = (0..<3).map { makeTask("\($0)") }
        let before = makeTask("closed before", isDone: true)
        try store.mainContext.save()
        let asked = tasks + [before]
        let note = KanbanCloseNote(closed: coordinator.setDoneState(asked, to: true), of: asked)
        #expect(note.closed.count == 3)
        #expect(note.stayed == 0)

        store.mainContext.delete(tasks[1])
        try store.mainContext.save()
        let opened = coordinator.setDoneState(note.reopenable(in: tasks + [before]), to: false)
        #expect(opened.map(\.title) == ["0", "2"])
        #expect(!tasks[0].isDone && !tasks[2].isDone)
        #expect(before.isDone)
    }

    @Test("Nothing to change is no change")
    func nothing() throws {
        let closed = makeTask("closed", isDone: true)
        closed.updatedAt = .distantPast
        try store.mainContext.save()
        #expect(coordinator.setDoneState([closed], to: true).isEmpty)
        #expect(coordinator.setDoneState([AgentTask](), to: false).isEmpty)
        #expect(closed.updatedAt == .distantPast)
    }
}
