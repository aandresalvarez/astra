import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Files sessions use persisted ownership", .serialized)
@MainActor
struct ShelfFilesOwnershipTests {
    @Test("Imported copies of a workspace keep documents and unsaved edits separate; releasing one preserves the other")
    func importedCopies() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let store = ShelfMarkdownSessionStore()
        let a = f.session(store, f.a)
        await a.open(f.fileA)
        a.updateContent("Unsaved A", ofDocument: f.fileA.path)
        let b = f.session(store, f.b)
        #expect(a !== b && b.documents.isEmpty)
        await b.open(f.fileB)
        #expect(f.session(store, f.a) === a)
        #expect(a.selectedDocument?.content == "Unsaved A" && a.selectedDocument?.isDirty == true)
        store.releaseSession(forWorkspaceID: f.a.id, ownerID: f.a.persistentModelID)
        #expect(f.session(store, f.b) === b)
        #expect(b.selectedDocument?.fileURL == f.fileB)
        #expect(f.session(store, f.a).documents.isEmpty)
    }

    @Test("A read that waited cannot start after it was cancelled")
    func queuedPreview() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let session = ShelfMarkdownSession()
        let request = session.prepareLoad(f.fileA)
        let pending = Task { await session.load(request) }
        session.cancelPendingDocumentLoad()
        #expect(await !pending.value)
        #expect(session.documents.isEmpty && session.selectedDocument == nil)
        #expect(await !session.load(request))
        #expect(await session.open(f.fileA))
        #expect(session.selectedDocument?.fileURL == f.fileA)
    }

    @MainActor
    private struct Fixture {
        let container: ModelContainer
        let root: URL
        let a: Workspace
        let b: Workspace
        var fileA: URL { root.appendingPathComponent("a.md") }
        var fileB: URL { root.appendingPathComponent("b.md") }
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("files-owners-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            container.mainContext.autosaveEnabled = false
            a = Workspace(name: "Files QA", primaryPath: root.path)
            b = Workspace(name: "Imported workspace", primaryPath: root.path)
            b.id = a.id
            container.mainContext.insert(a); container.mainContext.insert(b)
            try container.mainContext.save()
            try "A".write(to: fileA, atomically: true, encoding: .utf8)
            try "B".write(to: fileB, atomically: true, encoding: .utf8)
        }
        func session(_ store: ShelfMarkdownSessionStore, _ workspace: Workspace) -> ShelfMarkdownSession {
            store.session(forWorkspaceID: workspace.id, ownerID: workspace.persistentModelID)
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
}
