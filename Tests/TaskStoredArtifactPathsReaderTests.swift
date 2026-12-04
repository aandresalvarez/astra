import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("A task's artifact paths are read from the store, not its whole list")
@MainActor
struct TaskStoredArtifactPathsReaderTests {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func freshContext(_ container: ModelContainer) -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    @Test("Saved rows come back for their owner only, even beside a copy with the same UUID")
    func savedRowsForTheirOwnerOnly() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.autosaveEnabled = false
        let task = AgentTask(title: "Original", goal: "Original")
        let copy = AgentTask(title: "Imported", goal: "Imported")
        copy.id = task.id
        context.insert(task); context.insert(copy)
        for path in ["/tmp/report.md", "/tmp/notes.md", "/tmp/index.html"] {
            context.insert(Artifact(task: task, type: "markdown", path: path))
        }
        let written = Artifact(task: task, type: "Write", path: "/tmp/big.txt")
        written.content = String(repeating: "x", count: 100_000)
        context.insert(written)
        context.insert(Artifact(task: copy, type: "markdown", path: "/tmp/copy.md"))
        try context.save()

        let paths = try TaskStoredArtifactPathsReader.paths(
            ownedBy: task.persistentModelID, modelContext: freshContext(container))
        #expect(paths.sorted() == ["/tmp/big.txt", "/tmp/index.html", "/tmp/notes.md", "/tmp/report.md"])
        #expect(Set(paths) == Set(task.artifacts.map(\.path)))
        let copyPaths = try TaskStoredArtifactPathsReader.paths(
            ownedBy: copy.persistentModelID, modelContext: freshContext(container))
        #expect(copyPaths == ["/tmp/copy.md"])
    }

    @Test("Rows the main context has not saved count as the context holds them")
    func unsavedRowsComeFromTheContext() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.autosaveEnabled = false
        let task = AgentTask(title: "Task", goal: "Goal")
        let other = AgentTask(title: "Other", goal: "Other")
        context.insert(task); context.insert(other)
        let renamed = Artifact(task: task, type: "markdown", path: "report.md")
        let removed = Artifact(task: task, type: "markdown", path: "/tmp/removed.md")
        let kept = Artifact(task: task, type: "markdown", path: "/tmp/kept.md")
        context.insert(renamed); context.insert(removed); context.insert(kept)
        try context.save()

        renamed.path = "/tmp/report.md"
        context.delete(removed)
        context.insert(Artifact(task: task, type: "markdown", path: "/tmp/new.md"))
        context.insert(Artifact(task: other, type: "markdown", path: "/tmp/other.md"))

        let pending = TaskStoredArtifactPathsReader.pending(ownedBy: task.persistentModelID, in: context)
        #expect(pending.paths.sorted() == ["/tmp/new.md", "/tmp/report.md"])
        let paths = try TaskStoredArtifactPathsReader.paths(
            ownedBy: task.persistentModelID, pending: pending, modelContext: freshContext(container))
        #expect(paths.sorted() == ["/tmp/kept.md", "/tmp/new.md", "/tmp/report.md"])
    }

    @Test("A task with no rows reads as empty")
    func emptyTask() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Empty", goal: "Empty")
        context.insert(task)
        try context.save()
        let pending = TaskStoredArtifactPathsReader.pending(ownedBy: task.persistentModelID, in: context)
        #expect(pending.paths.isEmpty)
        #expect(try TaskStoredArtifactPathsReader.paths(
            ownedBy: task.persistentModelID, pending: pending, modelContext: freshContext(container)).isEmpty)
    }
}
