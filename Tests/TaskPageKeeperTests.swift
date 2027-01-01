import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// How long a task keeps its page.
@Suite("Page keeper")
@MainActor
struct TaskPageKeeperTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
    }

    private func task(_ title: String = "Example task", _ status: TaskStatus = .completed) -> AgentTask {
        let task = AgentTask(title: title, goal: "example")
        context.insert(task)
        task.status = status
        return task
    }

    @Test("Every open task keeps its page, whatever it does", arguments: TaskStatus.allCases)
    func open(status: TaskStatus) {
        #expect(!TaskPageOwnership.isOver(task("Open", status)))
    }

    @Test("A closed task and a deleted one lose it")
    func over() throws {
        let closed = task()
        closed.isDone = true
        #expect(TaskPageOwnership.isOver(closed))

        let deleted = task()
        try context.save()
        context.delete(deleted)
        try context.save()
        #expect(TaskPageOwnership.isOver(deleted))
    }

    @Test("The page of the composer goes to a task that was sent, and not to a draft")
    func composer() throws {
        let sent = task("Sent", .queued)
        // It has no identity that anybody finds later.
        #expect(!TaskPageOwnership.takesPageOfComposer(sent))
        let planned = task("Plan approved", .draft)
        let next = task("After another task", .draft)
        next.chainedFromID = sent.id
        try context.save()
        #expect(TaskPageOwnership.takesPageOfComposer(sent))
        #expect(!TaskPageOwnership.takesPageOfComposer(planned))
        #expect(TaskPageOwnership.takesPageOfComposer(next))
    }

    @Test("The task is found by its model, and not a copy that shares its ID")
    func copies() throws {
        let first = task("First")
        let copy = task("Copy")
        copy.id = first.id
        try context.save()
        #expect(try TaskPageOwnership.task(of: ShelfBrowserOwner(first), in: context) === first)
        #expect(try TaskPageOwnership.task(of: ShelfBrowserOwner(copy), in: context) === copy)

        let owner = ShelfBrowserOwner(first)
        context.delete(first)
        try context.save()
        #expect(try TaskPageOwnership.task(of: owner, in: context) == nil)
    }

    @Test("A page that was given before the first save of the task finds it by its ID")
    func unsaved() throws {
        let task = task()
        try context.save()
        #expect(try TaskPageOwnership.task(of: ShelfBrowserOwner(taskID: task.id), in: context) === task)
        #expect(try TaskPageOwnership.task(of: ShelfBrowserOwner(taskID: UUID()), in: context) == nil)

        // Two copies, and nothing that says which one.
        let copy = self.task("Copy")
        copy.id = task.id
        try context.save()
        #expect(try TaskPageOwnership.task(of: ShelfBrowserOwner(taskID: task.id), in: context) == nil)
    }
}
