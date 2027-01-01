import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Outputs in a new shelf tab")
@MainActor
struct WorkspaceShelfOutputsTests {
    @Test("With a task the list has its files, and without one the last files of the workspace")
    func outputs() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.task(minutesAgo: 20, files: ["notes.md": 20, "page.html": 10])
        try fixture.task(minutesAgo: 5, files: ["summary.md": 5])

        let outputs = WorkspaceShelfOutputs()
        await outputs.load(.init(task: first, workspace: fixture.workspace), container: fixture.container)
        #expect(outputs.rows.map(\.name) == ["page.html", "notes.md"])
        #expect(outputs.rows.first?.symbolName == WorkspaceShelfTab.browser.symbolName)

        await outputs.load(.init(task: nil, workspace: fixture.workspace), container: fixture.container)
        #expect(outputs.rows.map(\.name) == ["summary.md", "page.html", "notes.md"])
    }

    @Test("The files of one task never stand under another, and a new status keeps them")
    func otherTask() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.task(minutesAgo: 20, files: ["notes.md": 20])
        let second = try fixture.task(minutesAgo: 5, files: ["summary.md": 5])
        let outputs = WorkspaceShelfOutputs()
        await outputs.load(.init(task: first, workspace: fixture.workspace), container: fixture.container)
        #expect(outputs.rows.map(\.name) == ["notes.md"])

        // A read that was cancelled leaves what there was before it.
        func loadCancelled(_ task: AgentTask) async {
            let key = WorkspaceShelfOutputs.Key(task: task, workspace: fixture.workspace)
            let load = Task { await outputs.load(key, container: fixture.container) }
            load.cancel()
            await load.value
        }
        first.status = .completed
        await loadCancelled(first)
        #expect(outputs.rows.map(\.name) == ["notes.md"])
        await loadCancelled(second)
        #expect(outputs.rows.isEmpty)
    }

    @Test("Without a task and a workspace there is nothing to read")
    func nothing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.task(minutesAgo: 1, files: ["notes.md": 1])
        let outputs = WorkspaceShelfOutputs()
        await outputs.load(.init(task: nil, workspace: nil), container: fixture.container)
        #expect(outputs.rows.isEmpty)
    }

    @Test("A streamed answer does not start the read again, and the end of a run does")
    func key() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let task = try fixture.task(minutesAgo: 1, files: [:])
        task.status = .running
        let running = WorkspaceShelfOutputs.Key(task: task, workspace: fixture.workspace)
        task.updatedAt = Date()
        #expect(WorkspaceShelfOutputs.Key(task: task, workspace: fixture.workspace) == running)
        task.status = .completed
        #expect(WorkspaceShelfOutputs.Key(task: task, workspace: fixture.workspace) != running)
    }
}

/// A workspace with real files: the outputs of a task come from its folder.
@MainActor
private struct Fixture {
    let root: URL
    let container: ModelContainer
    let workspace: Workspace

    /// A read that is still going on after its test can ask for a task.
    private static var retained: [ModelContainer] = []

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-shelf-outputs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        workspace = Workspace(name: "Site", primaryPath: root.path)
        container.mainContext.autosaveEnabled = false
        container.mainContext.insert(workspace)
    }

    @discardableResult
    func task(minutesAgo: Double, files: [String: Double]) throws -> AgentTask {
        let task = AgentTask(title: "Example", goal: "Example", workspace: workspace)
        container.mainContext.insert(task)
        task.updatedAt = Date(timeIntervalSinceNow: -minutesAgo * 60)
        try container.mainContext.save()
        let folder = URL(fileURLWithPath: TaskWorkspaceAccess(task: task).canonicalTaskFolder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, age) in files {
            let file = folder.appendingPathComponent(name)
            try "Example output".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -age * 60)], ofItemAtPath: file.path
            )
        }
        return task
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
