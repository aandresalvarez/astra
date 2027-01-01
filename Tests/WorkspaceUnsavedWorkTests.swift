import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The question before text is lost: on quitting, with a window, and with a
/// workspace that is removed.
@Suite("Workspace unsaved work")
@MainActor
struct WorkspaceUnsavedWorkTests {
    /// A context that goes away takes its models with it, while a view or a
    /// later test can still ask them.
    private static var retained: [ModelContainer] = []

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        Self.retained.append(container)
        return container.mainContext
    }

    private func work(_ names: [String], save: @escaping @MainActor (String) -> String? = { _ in nil }) -> WorkspaceUnsavedWork {
        WorkspaceUnsavedWork(items: names.map { name in .init(name: "“\(name)”") { save(name) } })
    }

    /// A session with one document that was changed and not saved.
    private func editedSession(_ folder: FilesTestFolder, file name: String = "report.md") async throws -> ShelfMarkdownSession {
        let session = ShelfMarkdownSession()
        let file = try folder.write("before", to: name)
        await session.loadInBackground(file)
        session.updateContent("mine", ofDocument: file.path)
        return session
    }

    // MARK: Words

    @Test("The question names up to three documents, and counts the others", arguments: [
        (["a.md"], "Save your changes to “a.md”?", "If you don’t save them, they are lost."),
        (["a.md", "b.md"], "Save your changes to 2 documents?",
         "You changed “a.md” and “b.md”. If you don’t save the changes, they are lost."),
        (["a.md", "b.md", "c.md"], "Save your changes to 3 documents?",
         "You changed “a.md”, “b.md” and “c.md”. If you don’t save the changes, they are lost."),
        (["a.md", "b.md", "c.md", "d.md", "e.md"], "Save your changes to 5 documents?",
         "You changed “a.md”, “b.md”, “c.md” and 2 more. If you don’t save the changes, they are lost.")
    ])
    func words(names: [String], question: String, detail: String) {
        #expect(work(names).question == question)
        #expect(work(names).detail == detail)
    }

    @Test("Removing a workspace says what is lost with it")
    func removalNote() {
        #expect(work(["a.md"]).removalNote
            == "“a.md” has changes that are not saved. They are lost unless you save them.")
        #expect(work(["a.md", "b.md"]).removalNote
            == "“a.md” and “b.md” have changes that are not saved. They are lost unless you save them.")
    }

    // MARK: Answers

    @Test("Without unsaved text there is no question")
    func nothingUnsaved() {
        #expect(work([]).mayGoOn(ask: { _ in
            Issue.record("There is nothing to ask about")
            return .cancel
        }))
    }

    @Test("Cancel stays, and Don’t save goes on without a save")
    func cancelAndDiscard() {
        var saved: [String] = [], discarded = 0
        let work = work(["a.md"]) { saved.append($0); return nil }
        #expect(!work.mayGoOn(ask: { _ in .cancel }, onDiscard: { discarded += 1 }))
        #expect(discarded == 0)
        #expect(work.mayGoOn(ask: { _ in .discard }, onDiscard: { discarded += 1 }))
        #expect(discarded == 1)
        #expect(saved.isEmpty)
    }

    @Test("Save all saves everything, and stays when one of them failed")
    func saveAll() {
        var saved: [String] = [], reported: [WorkspaceUnsavedWork.Failure] = []
        #expect(work(["a.md", "b.md"]) { saved.append($0); return nil }
            .mayGoOn(ask: { _ in .save }, report: { reported.append($0) }))
        #expect(saved == ["a.md", "b.md"])
        #expect(reported.isEmpty)

        saved = []
        let failing = work(["a.md", "b.md"]) { saved.append($0); return $0 == "a.md" ? "The disk is full." : nil }
        #expect(!failing.mayGoOn(ask: { _ in .save }, report: { reported.append($0) }))
        #expect(saved == ["a.md", "b.md"])
        #expect(reported == [.init(title: "Your changes to “a.md” are not saved", reason: "The disk is full.")])
    }

    // MARK: Documents

    @Test("The unsaved documents are saved, and one that changed on disk is not")
    func documents() async throws {
        let folder = try FilesTestFolder()
        let session = try await editedSession(folder)
        await session.loadInBackground(try folder.write("clean", to: "clean.md"))
        let work = WorkspaceUnsavedWork.documents(in: [session])
        #expect(work.items.map(\.name) == ["“report.md”"])

        try folder.write("theirs", to: "report.md")
        #expect(work.save()?.reason.contains("changed on disk") == true)
        #expect(try folder.text(of: "report.md") == "theirs")

        session.saveDocument(folder.url.appendingPathComponent("report.md").path, overwriting: true)
        #expect(work.save() == nil)
        #expect(WorkspaceUnsavedWork.documents(in: [session]).isEmpty)
    }

    @Test("Quitting asks about the documents of every window, and never without workspace navigation")
    func quitting() async throws {
        let folder = try FilesTestFolder()
        let name = "quit-\(UUID()).md"
        let session = try await editedSession(folder, file: name)
        var asked: [[String]] = []
        // Other tests can have unsaved documents too. Cancel leaves them alone.
        let mayQuit = WorkspaceUnsavedWork.allowsQuitting(modelContext: nil, isEnabled: true) {
            asked.append($0.items.map(\.name))
            return .cancel
        }
        #expect(!mayQuit)
        #expect(asked.count == 1)
        #expect(asked.first?.contains("“\(name)”") == true)

        #expect(WorkspaceUnsavedWork.allowsQuitting(modelContext: nil, isEnabled: false) { _ in
            Issue.record("Today’s sidebar never asked")
            return .cancel
        })
        session.discardUnsavedText()
    }

    // MARK: The Context page

    @Test("Unsaved instructions and an open fact are saved, unless someone has to choose first")
    func context() throws {
        let context = try makeContext(), drafts = WorkspaceContextDraftStore()
        let workspace = Workspace(name: "Example", primaryPath: ""), other = Workspace(name: "Other", primaryPath: "")
        [workspace, other].forEach(context.insert)
        workspace.instructions = "Before"
        try context.save()
        let draft = drafts.draft(for: workspace)
        _ = drafts.draft(for: other)
        #expect(WorkspaceUnsavedWork.contexts(in: drafts, modelContext: context).isEmpty)

        draft.edit("After")
        #expect(WorkspaceUnsavedWork.contexts(in: drafts, modelContext: context).items.map(\.name)
            == ["the context of “Example”"])
        let saver = WorkspaceContextSaver(workspace: workspace) { _ in }
        let item = WorkspaceUnsavedWork.context(of: workspace, draft: draft, saver: saver)
        #expect(item.save() == nil)
        #expect(workspace.instructions == "After")
        #expect(!draft.hasUnsavedChanges)

        draft.edit("Mine")
        workspace.instructions = "Theirs"
        #expect(item.save()?.contains("changed somewhere else") == true)
        #expect(workspace.instructions == "Theirs")
        #expect(draft.text == "Mine")
    }

    // MARK: Removing a workspace

    @Test("Removing asks about the documents of that workspace, and only with workspace navigation")
    func removal() async throws {
        let context = try makeContext(), folder = try FilesTestFolder()
        let workspace = Workspace(name: "Example", primaryPath: folder.url.path), other = Workspace(name: "Other", primaryPath: "")
        [workspace, other].forEach(context.insert)
        try context.save()
        let store = ShelfMarkdownSessionStore()
        let session = store.session(
            for: nil, workspaceID: workspace.id, pinnedToTask: false, workspaceOwnerID: workspace.persistentModelID
        )
        let file = try folder.write("before", to: "report.md")
        await session.loadInBackground(file)
        session.updateContent("mine", ofDocument: file.path)

        var pending: Workspace? = workspace, removed: [UUID] = []
        let confirmation = WorkspaceRemovalConfirmation(
            pendingWorkspace: Binding(get: { pending }, set: { pending = $0 }), onRemove: { removed.append($0.id) }
        )
        #expect(confirmation.unsavedWork(of: workspace, in: nil).isEmpty)
        #expect(confirmation.unsavedWork(of: other, in: store).isEmpty)
        let unsaved = confirmation.unsavedWork(of: workspace, in: store)
        #expect(unsaved.items.map(\.name) == ["“report.md”"])

        // A save that is refused keeps the workspace.
        try folder.write("theirs", to: "report.md")
        confirmation.confirm(saving: unsaved)
        #expect(removed.isEmpty)
        #expect(pending == nil)

        pending = workspace
        session.saveDocument(file.path, overwriting: true)
        session.updateContent("mine again", ofDocument: file.path)
        confirmation.confirm(saving: unsaved)
        #expect(removed == [workspace.id])
        #expect(try folder.text(of: "report.md") == "mine again")
    }

    @Test("The documents of a removed workspace are not asked about again")
    func released() async throws {
        let folder = try FilesTestFolder(), store = ShelfMarkdownSessionStore(), id = UUID()
        let session = store.session(for: nil, workspaceID: id, pinnedToTask: false)
        let file = try folder.write("before", to: "report.md")
        await session.loadInBackground(file)
        session.updateContent("mine", ofDocument: file.path)
        #expect(!WorkspaceUnsavedWork.documents(in: store.openSessions).isEmpty)
        store.releaseSession(forWorkspaceID: id)
        #expect(WorkspaceUnsavedWork.documents(in: store.openSessions).isEmpty)
        #expect(WorkspaceUnsavedWork.documents(in: [session]).isEmpty)
    }

    // MARK: Closing a window

    private final class WindowOwner: NSObject, NSWindowDelegate {
        var allowsClosing = true
        var titlesAsked = 0

        func windowShouldClose(_ sender: NSWindow) -> Bool { allowsClosing }
        func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
            titlesAsked += 1
            return nil
        }
    }

    @Test("The window asks before it closes, and its owner still gets everything else")
    func window() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let owner = WindowOwner()
        window.delegate = owner
        let view = WorkspaceWindowCloseView(frame: .zero)
        var asked = 0, mayClose = false
        view.mayClose = { asked += 1; return mayClose }
        let content = try #require(window.contentView)
        content.addSubview(view)

        #expect(window.delegate !== owner)
        #expect(window.delegate?.windowShouldClose?(window) == false)
        #expect(asked == 1)
        mayClose = true
        #expect(window.delegate?.windowShouldClose?(window) == true)
        // The owner of the window can say no first, and then nobody is asked.
        owner.allowsClosing = false
        #expect(window.delegate?.windowShouldClose?(window) == false)
        #expect(asked == 2)
        _ = window.fieldEditor(true, for: nil)
        #expect(owner.titlesAsked > 0)

        view.removeFromSuperview()
        #expect(window.delegate === owner)
    }
}
