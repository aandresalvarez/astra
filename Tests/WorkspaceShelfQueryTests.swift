import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("The query of the open task in the shelf")
@MainActor
struct WorkspaceShelfQueryTests {
    private let container: ModelContainer
    private let task: PersistentIdentifier
    private let other: PersistentIdentifier
    private nonisolated static let path = "/example/report.sql"

    init() throws {
        container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let tasks = ["First", "Second"].map { AgentTask(title: $0, goal: $0) }
        tasks.forEach(container.mainContext.insert)
        try container.mainContext.save()
        task = tasks[0].persistentModelID
        other = tasks[1].persistentModelID
    }

    private func document(_ id: String, path: String? = nil, sql: String = "", saved: String = "") -> ShelfQueryDocument {
        ShelfQueryDocument(id: id, title: id, sql: sql, sourcePath: path, isGenerated: false, savedSQL: saved)
    }

    private func step(
        _ query: WorkspaceShelfQuery, path: String = path, _ documents: [ShelfQueryDocument], selected: String
    ) -> WorkspaceShelfQuery.Step {
        query.step(for: task, path: path, documents: documents, selectedID: selected)
    }

    @Test("A task that was just opened brings its own query")
    func otherTask() {
        var query = WorkspaceShelfQuery()
        let written = document("written", sql: "SELECT 1")
        #expect(step(query, [written], selected: "written") == .load(Self.path))
        query.show(other)
        #expect(step(query, [written], selected: "written") == .load(Self.path))
        #expect(step(query, path: "", [written], selected: "written") == .openBlank(nil))
        #expect(step(query, path: "", [written, document("blank")], selected: "written") == .openBlank("blank"))
    }

    @Test("Text that is not saved is not read again from the file")
    func unsaved() {
        let edited = document(Self.path, path: Self.path, sql: "SELECT 2", saved: "SELECT 1")
        #expect(step(WorkspaceShelfQuery(), [edited], selected: "") == .select(Self.path))
        let saved = document(Self.path, path: Self.path, sql: "SELECT 1", saved: "SELECT 1")
        #expect(step(WorkspaceShelfQuery(), [saved], selected: "") == .load(Self.path))
    }

    @Test("A write to the task never takes the place of the query that the person writes")
    func sameTask() {
        var query = WorkspaceShelfQuery()
        query.show(task)
        let file = document(Self.path, path: Self.path, sql: "SELECT 1", saved: "SELECT 1")
        #expect(step(query, [file, document("written", sql: "SELECT")], selected: "written") == .stay)
        #expect(step(query, [file], selected: Self.path) == .stay)
        #expect(step(query, path: "", [file], selected: Self.path) == .stay)
        // Also not before the first letter in a query that the person just made.
        #expect(step(query, [file, document("new")], selected: "new") == .stay)
    }

    @Test("The blank query that waited for the file makes room for it")
    func waiting() {
        var query = WorkspaceShelfQuery()
        query.show(task, blankID: "blank")
        #expect(step(query, [document("blank")], selected: "blank") == .load(Self.path))
        #expect(step(query, path: "", [document("blank")], selected: "blank") == .stay)
        #expect(step(query, [document("blank", sql: "S")], selected: "blank") == .stay)
        #expect(step(query, [document("blank"), document("new")], selected: "new") == .stay)
        query.show(task)
        #expect(step(query, [document("blank")], selected: "blank") == .stay)
    }
}
