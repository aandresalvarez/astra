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
        WorkspaceUnsavedWork(items: names.map { name in .init(name: "“\(name)”", isDocument: true) { save(name) } })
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

    @Test("With something else than documents, the question does not call them that")
    func wordsForMore() {
        var work = work(["a.md"])
        work.items.append(.init(name: "the new routine “Weekly report”") { nil })
        #expect(work.question == "Save your changes in 2 places?")
        #expect(work.detail
            == "You changed “a.md” and the new routine “Weekly report”. If you don’t save the changes, they are lost.")
        work.items.removeFirst()
        #expect(work.question == "Save your changes to the new routine “Weekly report”?")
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

    @Test("Quitting asks about the documents of every window")
    func quitting() async throws {
        let folder = try FilesTestFolder()
        let name = "quit-\(UUID()).md"
        let session = try await editedSession(folder, file: name)
        var asked: [[String]] = []
        // Other tests can have unsaved documents too. Cancel leaves them alone.
        let mayQuit = WorkspaceUnsavedWork.allowsQuitting(modelContext: nil, windows: []) {
            asked.append($0.items.map(\.name))
            return .cancel
        }
        #expect(!mayQuit)
        #expect(asked.count == 1)
        #expect(asked.first?.contains("“\(name)”") == true)
        session.discardUnsavedText()
    }

    // MARK: Routines

    private func type(_ request: String, in state: RoutinePagesState, _ workspace: Workspace) {
        var draft = state.draft(in: workspace.id) ?? RoutineDraft()
        draft.request = request
        state.setDraft(draft, in: workspace.id)
    }

    @Test("The text of a routine and a new routine are named and saved")
    func routines() throws {
        let fixture = try RoutinePagesFixture(), state = RoutinePagesState()
        let routine = try fixture.routine("Morning check", request: "One"), workspace = fixture.workspace
        func work() -> WorkspaceUnsavedWork { .routines(in: [state], modelContext: fixture.context) }
        state.showNew(in: workspace.id)
        #expect(work().isEmpty)

        state.setRequest("Two", of: routine, in: workspace.id)
        type("List the requests.", in: state, workspace)
        #expect(work().items.map(\.name) == ["the routine “Morning check”", "the new routine “List the requests”"])
        #expect(work().save() == nil)
        #expect(routine.goal == "Two")
        #expect(workspace.schedules.map(\.goal).sorted() == ["List the requests.", "Two"])
        #expect(work().isEmpty)
    }

    @Test("A routine that cannot be saved says why, and stays")
    func routinesNotSaved() throws {
        let fixture = try RoutinePagesFixture(), state = RoutinePagesState()
        let routine = try fixture.routine("Morning check", request: "One"), workspace = fixture.workspace
        func reason() -> String? { WorkspaceUnsavedWork.routines(in: [state], modelContext: fixture.context).save()?.reason }
        state.setRequest("  ", of: routine, in: workspace.id)
        #expect(reason()?.contains("It has no request now. Open Routines") == true)
        workspace.archivedAt = Date()
        state.setRequest("Two", of: routine, in: workspace.id)
        #expect(reason()?.contains("archived") == true)
        #expect(state.isEdited(routine, in: workspace.id) && routine.goal == "One")
        workspace.archivedAt = nil
        state.discardUnsavedText()
        #expect(reason() == nil)

        state.showNew(in: workspace.id)
        var draft = RoutineDraft()
        draft.name = "Weekly report"
        state.setDraft(draft, in: workspace.id)
        let work = WorkspaceUnsavedWork.routines(in: [state], modelContext: fixture.context)
        #expect(work.save() == .init(
            title: "Your changes to the new routine “Weekly report” are not saved",
            reason: "It has no request yet. Open Routines to finish or cancel it."
        ))
        draft.request = "Write the report"
        draft.timing.every = .once
        draft.timing.day = Date(timeIntervalSince1970: 0)
        state.setDraft(draft, in: workspace.id)
        #expect(reason()?.contains("Its time has passed.") == true)
        #expect(state.hasUnsavedDraft(in: workspace.id) && workspace.schedules.count == 1)
    }

    @Test("Two windows with another text of one routine: the second does not replace the first")
    func sameRoutineInTwoWindows() throws {
        let fixture = try RoutinePagesFixture(), windows = [RoutinePagesState(), RoutinePagesState()]
        let routine = try fixture.routine("Morning check", request: "One"), id = fixture.workspace.id
        for (state, text) in zip(windows, ["Two", "Three"]) { state.setRequest(text, of: routine, in: id) }
        let work = WorkspaceUnsavedWork.routines(in: windows, modelContext: fixture.context)
        #expect(work.items.count == 2)
        #expect(work.save()?.reason.contains("Another window has saved another text") == true)
        #expect(routine.goal == "Two")
        #expect(windows[1].request(of: routine, in: id) == "Three")
    }

    @Test("The routines of a deleted workspace are not asked about")
    func deletedWorkspace() throws {
        let fixture = try RoutinePagesFixture(), state = RoutinePagesState()
        state.showNew(in: fixture.workspace.id)
        type("List the requests.", in: state, fixture.workspace)
        fixture.context.delete(fixture.workspace)
        try fixture.context.save()
        #expect(WorkspaceUnsavedWork.routines(in: [state], modelContext: fixture.context).isEmpty)
    }

    // MARK: Capabilities

    private struct Refusal: LocalizedError {
        var errorDescription: String? { "The disk is full." }
    }

    @Test("A complete capability is saved, and its page goes on from there")
    func capabilities() {
        let state = CapabilityPagesState(), new = CapabilityRoute.new(startsWithServer: false)
        state.show(new)
        let model = state.form(at: new)
        var saved: [CapabilityForm] = [], fails = true
        func work() -> WorkspaceUnsavedWork {
            .capabilities(in: [state]) { form, _ in
                if fails { throw Refusal() }
                saved.append(form)
                return "example-notes"
            }
        }
        #expect(work().isEmpty)
        model.change { $0.instructions = "Count the files." }
        #expect(work().items.map(\.name) == ["the new capability"])
        #expect(work().save()?.reason == "Something is missing. Open All capabilities to finish or cancel it.")
        model.change { $0.name = " Delivery checks " }
        #expect(work().items.map(\.name) == ["the new capability “Delivery checks”"])
        #expect(work().save()?.reason == "The disk is full. Open All capabilities to finish or cancel it.")
        #expect(saved.isEmpty && state.unsavedForms.count == 1)

        fails = false
        #expect(work().save() == nil)
        #expect(saved.map(\.instructions) == ["Count the files."])
        #expect(state.unsavedForms.isEmpty && state.route == .capability("example-notes"))
    }

    @Test("What asks a question of its own is not saved, and what is typed for a server is not shown")
    func capabilitiesWithAQuestion() {
        let state = CapabilityPagesState(), server = CapabilityRoute.new(startsWithServer: true)
        func work() -> WorkspaceUnsavedWork {
            .capabilities(in: [state]) { _, _ in Issue.record("It was saved."); return "" }
        }
        state.form(at: server).change { $0.name = "Papers"; $0.server = "npx papers --key not-a-real-token" }
        #expect(work().items.map(\.name) == ["the new capability “Papers”"])
        let failure = work().save()
        #expect(failure?.reason.hasPrefix("Its server is not checked yet.") == true)
        for text in [work().question, work().detail, failure?.title, failure?.reason] {
            #expect(text?.contains("not-a-real-token") == false)
        }
        state.cancelForm(at: server)

        let edit = CapabilityRoute.edit("example-notes")
        let model = state.form(at: edit, editing: CapabilityPagesFixture.package())
        #expect(work().isEmpty)
        model.change { $0.line = "Mine" }
        model.follow(nil)
        #expect(work().items.map(\.name) == ["the capability “Meeting notes”"])
        #expect(work().save()?.reason.hasPrefix("It was removed in another window.") == true)
        #expect(state.holdsText(at: edit))
    }

    @Test("A connection is only saved on its page, where its key is")
    func connection() {
        typealias Fixture = CapabilityPagesFixture
        let state = CapabilityPagesState()
        var form = ConnectionForm(kind: Fixture.jira, workspace: Fixture.id(1))
        func work() -> WorkspaceUnsavedWork { .capabilities(in: [state]) { _, _ in "" } }
        form[Fixture.emailField] = "team@example.org"
        state.setConnectionForm(form, of: "jira-workflow")
        #expect(work().items.map(\.name) == ["the new connection to Jira"])
        form.name = "Team Jira"
        state.setConnectionForm(form, of: "jira-workflow")
        #expect(work().items.map(\.name) == ["the new connection “Team Jira”"])
        #expect(work().save()?.reason.contains("Open All capabilities") == true)
        #expect(state.connectionForm(of: "jira-workflow") == form)
    }

    // MARK: All of it

    @Test("Quitting asks about the routines and the capabilities of two windows, and closing one only about its own")
    func twoWindows() throws {
        let fixture = try RoutinePagesFixture()
        let routines = [RoutinePagesState(), RoutinePagesState()], capabilities = [CapabilityPagesState(), CapabilityPagesState()]
        let new = CapabilityRoute.new(startsWithServer: false)
        for (number, state) in routines.enumerated() {
            state.showNew(in: fixture.workspace.id)
            type("Routine \(number) of this test", in: state, fixture.workspace)
        }
        for (number, state) in capabilities.enumerated() {
            state.form(at: new).change { $0.name = "Capability \(number) of this test" }
        }
        defer { capabilities.forEach { $0.discardUnsavedText() } }
        func asked(_ question: (@MainActor (WorkspaceUnsavedWork) -> WorkspaceUnsavedWork.Answer) -> Bool) -> [String] {
            var names: [String] = []
            // Other tests can have unsaved text too. Cancel leaves it alone.
            #expect(!question { names = $0.items.map(\.name); return .cancel })
            return names
        }
        func name(_ kind: String, _ number: Int) -> String { "the new \(kind.lowercased()) “\(kind) \(number) of this test”" }
        let all = Set([name("Routine", 0), name("Routine", 1), name("Capability", 0), name("Capability", 1)])
        #expect(all.isSubset(of: asked {
            WorkspaceUnsavedWork.allowsQuitting(modelContext: fixture.context, windows: [], ask: $0)
        }))

        let first = WorkspaceWindowText(documents: [], routines: [routines[0]], capabilities: [capabilities[0]])
        #expect(asked { ask in
            WorkspaceUnsavedWork.allowsClosing(nil, with: first, modelContext: fixture.context, ask: { work, _ in ask(work) })
        } == [name("Routine", 0), name("Capability", 0)])

        // The window can live on for a while. Nobody asks about its text again.
        #expect(WorkspaceUnsavedWork.allowsClosing(nil, with: first, modelContext: fixture.context, ask: { _, _ in .discard }))
        #expect(first.unsavedWork(modelContext: fixture.context).isEmpty)
        let left = asked { WorkspaceUnsavedWork.allowsQuitting(modelContext: fixture.context, windows: [], ask: $0) }
        #expect(all.intersection(left) == [name("Routine", 1), name("Capability", 1)])
        #expect(fixture.workspace.schedules.isEmpty)
    }

    @Test("The question and the reason of a failure stand over the window that closes")
    func alertsOverTheWindow() async throws {
        let folder = try FilesTestFolder()
        let session = try await editedSession(folder)
        try folder.write("theirs", to: "report.md")
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let text = WorkspaceWindowText(documents: [session], routines: [], capabilities: [])
        var over: [NSWindow?] = []
        #expect(!WorkspaceUnsavedWork.allowsClosing(
            window, with: text, modelContext: nil,
            ask: { _, window in over.append(window); return .save },
            report: { _, window in over.append(window) }
        ))
        #expect(over == [window, window])
    }

    @Test("A window that is gone is not asked about")
    func goneWindow() {
        weak var routines: RoutinePagesState?, capabilities: CapabilityPagesState?
        autoreleasepool {
            let state = RoutinePagesState(), pages = CapabilityPagesState()
            (routines, capabilities) = (state, pages)
            #expect(RoutinePagesState.inUse.contains { $0 === state })
            #expect(CapabilityPagesState.inUse.contains { $0 === pages })
        }
        #expect(routines == nil && capabilities == nil)
    }

    // MARK: A field that has the cursor

    @Test("A field loses the keyboard before the question and gets it back after Cancel, and a text view keeps it")
    func cursor() throws {
        _ = NSApplication.shared
        func window(with view: NSView) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 200, height: 200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            view.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
            window.contentView?.addSubview(view)
            #expect(window.makeFirstResponder(view))
            return window
        }
        let field = NSTextField(string: "Team Jira"), text = NSTextView()
        text.string = "A longer text"
        let fieldWindow = window(with: field), textWindow = window(with: text)
        defer { [fieldWindow, textWindow].forEach { $0.close() } }
        try #require(fieldWindow.firstResponder as? NSTextView).setSelectedRange(NSRange(location: 4, length: 0))
        text.setSelectedRange(NSRange(location: 2, length: 3))

        let returnCursor = WorkspaceFieldEditing.end(in: [fieldWindow, textWindow])
        #expect(fieldWindow.firstResponder === fieldWindow)
        #expect(textWindow.firstResponder === text)
        returnCursor()
        #expect((fieldWindow.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: 4, length: 0))
        #expect(field.currentEditor() != nil)
        #expect(textWindow.firstResponder === text && text.selectedRange() == NSRange(location: 2, length: 3))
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

        // Quitting stops when the store did not take the text.
        draft.edit("Later")
        let broken = WorkspaceContextSaver(workspace: workspace) { _ in throw CocoaError(.fileWriteUnknown) }
        #expect(WorkspaceUnsavedWork.context(of: workspace, draft: draft, saver: broken).save()
            == WorkspaceContextSaver.notSaved)
        #expect(draft.text == "Later" && draft.hasUnsavedChanges)

        draft.edit("Mine")
        workspace.instructions = "Theirs"
        #expect(item.save()?.contains("changed somewhere else") == true)
        #expect(workspace.instructions == "Theirs")
        #expect(draft.text == "Mine")
    }

    // MARK: Removing a workspace

    @Test("The documents of a removed workspace are not asked about again")
    func released() async throws {
        let folder = try FilesTestFolder(), store = ShelfMarkdownSessionStore(), id = UUID()
        let session = store.session(forWorkspaceID: id)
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
