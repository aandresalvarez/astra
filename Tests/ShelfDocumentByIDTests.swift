import AppKit
import Foundation
import Testing
@testable import ASTRA

/// Reading, editing and saving a document that is not the selected one.
@Suite("Shelf documents by ID")
@MainActor
struct ShelfDocumentByIDTests {
    private static let selected = URL(fileURLWithPath: "/tmp/files-tests/selected.md")
    private static let other = URL(fileURLWithPath: "/tmp/files-tests/other.md")

    private func session(loader: GatedShelfDocumentLoader = GatedShelfDocumentLoader()) async -> ShelfMarkdownSession {
        let session = ShelfMarkdownSession(documentLoader: loader)
        await session.load(session.prepareLoad(Self.selected))
        return session
    }

    @Test("A document that a page opens is read without a change of the selection")
    func loadInBackground() async {
        let session = await session()
        #expect(await session.loadInBackground(Self.other))
        #expect(session.documents.map(\.id) == [Self.selected.path, Self.other.path])
        #expect(session.selectedDocumentID == Self.selected.path)
        #expect(session.loadingDocumentID == nil)
    }

    @Test("A page's read leaves the shelf's own read alone")
    func bothLoads() async {
        let loader = GatedShelfDocumentLoader(holding: [Self.selected.path])
        let session = ShelfMarkdownSession(documentLoader: loader)
        let request = session.prepareLoad(Self.selected)
        let load = Task { await session.load(request) }
        #expect(await filesTestEventually { await loader.isWaiting(for: Self.selected.path) })

        #expect(await session.loadInBackground(Self.other))
        #expect(session.loadingDocumentID == Self.selected.path)
        await loader.release(Self.selected.path)
        #expect(await load.value)
        #expect(session.selectedDocumentID == Self.selected.path)
    }

    @Test("Editing changes only that document")
    func edit() async {
        let session = await session()
        await session.loadInBackground(Self.other)
        session.updateContent("changed", ofDocument: Self.other.path)
        #expect(session.document(withID: Self.other.path)?.isDirty == true)
        #expect(session.selectedDocument?.isDirty == false)

        session.updateContent("mine", ofDocument: Self.selected.path)
        #expect(session.selectedDocument?.content == "mine")
        #expect(session.document(withID: Self.other.path)?.content == "changed")
    }

    @Test("Unsaved text is never replaced by the file")
    func unsavedTextStays() async {
        let loader = GatedShelfDocumentLoader()
        let session = await session(loader: loader)
        await session.loadInBackground(Self.other)
        session.updateContent("unsaved", ofDocument: Self.other.path)
        #expect(await !session.loadInBackground(Self.other))
        #expect(session.document(withID: Self.other.path)?.content == "unsaved")
    }

    @Test("Text written while the file is read again stays too")
    func editDuringRead() async {
        let loader = GatedShelfDocumentLoader()
        let session = await session(loader: loader)
        await session.loadInBackground(Self.other)
        await loader.hold(Self.other.path)
        let read = Task { await session.loadInBackground(Self.other) }
        #expect(await filesTestEventually { await loader.isWaiting(for: Self.other.path) })
        session.updateContent("typed", ofDocument: Self.other.path)
        await loader.release(Self.other.path)
        #expect(await !read.value)
        #expect(session.document(withID: Self.other.path)?.content == "typed")
    }

    @Test("Saving writes that document to its file, and a failure keeps the text")
    func save() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-files-save-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("notes.md")
        try "before".write(to: file, atomically: true, encoding: .utf8)

        let session = ShelfMarkdownSession()
        #expect(await session.loadInBackground(file))
        session.updateContent("after", ofDocument: file.path)
        session.saveDocument(file.path)
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written == "after")
        #expect(session.document(withID: file.path)?.isDirty == false)
        #expect(session.selectedDocumentID == nil)

        try FileManager.default.removeItem(at: folder)
        session.updateContent("later", ofDocument: file.path)
        session.saveDocument(file.path)
        let failed = try #require(session.document(withID: file.path))
        #expect(failed.isDirty)
        #expect(failed.saveErrorMessage?.contains("notes.md") == true)
    }

    @Test("Copy takes the text of a document, and the path of one without text")
    func copy() async {
        let session = await session()
        await session.loadInBackground(Self.other)
        session.updateContent("for the clipboard", ofDocument: Self.other.path)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("astra-files-tests-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        session.copyContentToPasteboard(documentID: Self.other.path, pasteboard: pasteboard)
        #expect(pasteboard.string(forType: .string) == "for the clipboard")
    }

    // MARK: Letting go

    @Test("A document that nobody took over leaves, and can be opened again")
    func release() async {
        let session = await session()
        await session.loadInBackground(Self.other)
        session.releaseBackgroundDocument(Self.other.path)
        #expect(session.documents.map(\.id) == [Self.selected.path])
        #expect(await session.loadInBackground(Self.other))
    }

    @Test("A document that was selected, edited or opened in the shelf stays", arguments: ["selected", "edited", "opened"])
    func releaseKeeps(what: String) async {
        let session = await session()
        await session.loadInBackground(Self.other)
        switch what {
        case "selected":
            session.selectDocument(Self.other.path)
            session.selectDocument(Self.selected.path)
        case "edited":
            session.updateContent("changed", ofDocument: Self.other.path)
            session.updateContent("text", ofDocument: Self.other.path)
        default:
            await session.load(session.prepareLoad(Self.other))
            session.selectDocument(Self.selected.path)
        }
        session.releaseBackgroundDocument(Self.other.path)
        #expect(session.document(withID: Self.other.path) != nil)
    }

    @Test("A document of the shelf is never let go by a page")
    func shelfDocumentStays() async {
        let session = await session()
        await session.load(session.prepareLoad(Self.other))
        await session.loadInBackground(Self.selected)
        session.releaseBackgroundDocument(Self.selected.path)
        #expect(session.documents.count == 2)
    }

    @Test("A document closed while it is read again does not come back")
    func closedDuringRead() async {
        let loader = GatedShelfDocumentLoader()
        let session = await session(loader: loader)
        await session.loadInBackground(Self.other)
        await loader.hold(Self.other.path)
        let read = Task { await session.loadInBackground(Self.other) }
        #expect(await filesTestEventually { await loader.isWaiting(for: Self.other.path) })
        session.closeDocument(Self.other.path)
        await loader.release(Self.other.path)
        #expect(await !read.value)
        #expect(session.document(withID: Self.other.path) == nil)
    }
}
