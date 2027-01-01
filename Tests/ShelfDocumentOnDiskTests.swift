import Foundation
import Testing
@testable import ASTRA

/// What happens to a document when something else writes its file.
@Suite("Shelf documents and their files")
@MainActor
struct ShelfDocumentOnDiskTests {
    private func edited(_ folder: FilesTestFolder, in session: ShelfMarkdownSession) async throws -> URL {
        let file = try folder.write("before", to: "report.md")
        await session.loadInBackground(file)
        session.updateContent("mine", ofDocument: file.path)
        return file
    }

    // MARK: Saving

    // The second text is as long as the one that was read, so only its date tells.
    @Test("A save does not write over a file that changed since it was read", arguments: ["theirs, longer", "theirs"])
    func conflict(theirs: String) async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        try folder.write(theirs, to: "report.md")

        session.saveDocument(file.path)
        #expect(try folder.text(of: "report.md") == theirs)
        let document = try #require(session.document(withID: file.path))
        #expect(document.isChangedOnDisk)
        #expect(document.isDirty)
        #expect(document.content == "mine")

        // Asking again changes nothing, and neither does writing on.
        session.updateContent("mine too", ofDocument: file.path)
        session.saveDocument(file.path)
        #expect(try folder.text(of: "report.md") == theirs)
    }

    @Test("A file with other text is another one, also with the size and the date of the one that was read", arguments: [true, false])
    func sameSizeAndDate(isReplaced: Bool) async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        let date = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        try "theirs".write(to: file, atomically: isReplaced, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        session.saveDocument(file.path)
        #expect(try folder.text(of: "report.md") == "theirs")
        #expect(session.document(withID: file.path)?.isChangedOnDisk == true)
    }

    @Test("A file that was only touched, or written again with the same text, is no conflict")
    func sameText() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        try folder.write("before", to: "report.md")
        session.saveDocument(file.path)
        #expect(try folder.text(of: "report.md") == "mine")
        #expect(session.document(withID: file.path)?.isChangedOnDisk == false)
    }

    @Test("Save anyway writes, and the next save is an ordinary one")
    func saveAnyway() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        try folder.write("theirs", to: "report.md")
        session.saveDocument(file.path)
        session.saveDocument(file.path, overwriting: true)
        #expect(try folder.text(of: "report.md") == "mine")
        #expect(session.document(withID: file.path)?.isChangedOnDisk == false)
        #expect(session.document(withID: file.path)?.isDirty == false)

        session.updateContent("mine again", ofDocument: file.path)
        session.saveDocument(file.path)
        #expect(try folder.text(of: "report.md") == "mine again")
    }

    @Test("The file on disk takes the place of the text when the person chooses it")
    func useFileOnDisk() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        try folder.write("theirs", to: "report.md")
        session.saveDocument(file.path)
        await session.useFileOnDisk(file.path)
        let document = try #require(session.document(withID: file.path))
        #expect(document.content == "theirs")
        #expect(!document.isDirty)
        #expect(!document.isChangedOnDisk)
    }

    @Test("What is written while the file is read stays")
    func writingOnWhileFileIsRead() async throws {
        let folder = try FilesTestFolder(), loader = HeldDiskDocumentLoader()
        let session = ShelfMarkdownSession(documentLoader: loader)
        let file = try await edited(folder, in: session)
        try folder.write("theirs", to: "report.md")
        session.saveDocument(file.path)
        await loader.hold()
        let read = Task { await session.useFileOnDisk(file.path) }
        #expect(await filesTestEventually { await loader.isWaiting })
        session.updateContent("mine and more", ofDocument: file.path)
        await loader.release()
        await read.value
        var document = try #require(session.document(withID: file.path))
        #expect(document.content == "mine and more")
        // The question is still there, and its answer is about this text now.
        #expect(document.isDirty && document.isChangedOnDisk)
        await session.useFileOnDisk(file.path)
        document = try #require(session.document(withID: file.path))
        #expect(document.content == "theirs" && !document.isDirty && !document.isChangedOnDisk)
    }

    @Test("A file that cannot be read leaves the text, and says why")
    func unreadableFileOnDisk() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        try FileManager.default.removeItem(at: file)
        await session.useFileOnDisk(file.path)
        #expect(session.document(withID: file.path)?.content == "mine")
        #expect(session.document(withID: file.path)?.saveErrorMessage?.contains("report.md") == true)

        // Nobody else's text is lost when the file is gone.
        session.saveDocument(file.path)
        #expect(try folder.text(of: "report.md") == "mine")
    }

    @Test("A file that is no longer text that ASTRA reads leaves the text, and says why")
    func otherFormatOnDisk() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        let theirs = try #require("theirs é".data(using: .utf16))
        try theirs.write(to: file)
        session.saveDocument(file.path)
        await session.useFileOnDisk(file.path)
        let document = try #require(session.document(withID: file.path))
        #expect(document.content == "mine" && document.isDirty && document.kind == .markdown)
        #expect(document.saveErrorMessage?.contains("report.md") == true)
        // The question stays, and both files too.
        #expect(document.isChangedOnDisk)
        #expect(try Data(contentsOf: file) == theirs)
        session.saveDocument(file.path, overwriting: true)
        #expect(try folder.text(of: "report.md") == "mine")
    }

    // MARK: Reading again

    @Test("A document that comes back on screen is read again only when its file changed")
    func refresh() async throws {
        let folder = try FilesTestFolder(), loader = HeldDiskDocumentLoader()
        let session = ShelfMarkdownSession(documentLoader: loader)
        let file = try folder.write("before", to: "report.md")
        await session.loadInBackground(file)
        await session.refreshDocument(file.path)
        #expect(await loader.loadCount == 1)

        try folder.write("after", to: "report.md")
        await session.refreshDocument(file.path)
        #expect(session.document(withID: file.path)?.content == "after")
        #expect(await loader.loadCount == 2)

        session.updateContent("mine", ofDocument: file.path)
        try folder.write("later", to: "report.md")
        await session.refreshDocument(file.path)
        #expect(session.document(withID: file.path)?.content == "mine")
        #expect(await loader.loadCount == 2)
    }

    @Test("A read that began before a save does not bring the old text back", arguments: ["page", "shelf"])
    func readDuringSave(reader: String) async throws {
        let folder = try FilesTestFolder(), loader = HeldDiskDocumentLoader()
        let session = ShelfMarkdownSession(documentLoader: loader)
        let file = try folder.write("before", to: "report.md")
        await session.load(session.prepareLoad(file))
        await loader.hold()
        let request = session.prepareLoad(file)
        let read = Task { () -> Bool in
            if reader == "page" { return await session.loadInBackground(file) }
            return await session.load(request)
        }
        #expect(await filesTestEventually { await loader.isWaiting })
        session.updateContent("mine", ofDocument: file.path)
        session.saveDocument(file.path)
        await loader.release()
        #expect(await !read.value)
        #expect(session.document(withID: file.path)?.content == "mine")
        #expect(session.document(withID: file.path)?.isDirty == false)
        #expect(session.loadingDocumentID == nil)
    }

    // MARK: One file, two paths

    @Test("A file that is open with another path is the same document, with its first name")
    func secondPath() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let real = folder.url.appendingPathComponent("real"), link = folder.url.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let file = try folder.write("text", to: "real/report.md")
        let linked = link.appendingPathComponent("report.md")

        let state = WorkspaceFilesState()
        await state.open(linked, in: session)
        #expect(await session.openDocumentID(of: file) == linked.path)
        #expect(await session.openDocumentID(of: real.appendingPathComponent("other.md")) == nil)

        await state.open(file, in: session)
        #expect(session.documents.map(\.fileURL.path) == [linked.path])
        #expect(state.documentID == linked.path)
        // The tree marks the row that was clicked.
        #expect(state.selectedPath == file.path)
        #expect(!state.isOpening)

        session.closeDocument(linked.path)
        state.documentsChanged(in: session)
        #expect(state.selectedPath == nil)
    }

    // MARK: Letting go

    @Test("Discarding goes back to the saved text of every document")
    func discard() async throws {
        let folder = try FilesTestFolder(), session = ShelfMarkdownSession()
        let file = try await edited(folder, in: session)
        #expect(ShelfMarkdownSession.inUse.contains { $0 === session })
        session.discardUnsavedText()
        #expect(session.document(withID: file.path)?.content == "before")
        #expect(session.document(withID: file.path)?.isDirty == false)
        #expect(try folder.text(of: "report.md") == "before")
    }
}
