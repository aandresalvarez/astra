import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Which document the Files page shows, and what its line offers.
@Suite("Workspace files page")
@MainActor
struct WorkspaceFilesPageTests {
    private static let first = URL(fileURLWithPath: "/tmp/files-tests/first.md")
    private static let second = URL(fileURLWithPath: "/tmp/files-tests/second.md")
    private static let shelf = URL(fileURLWithPath: "/tmp/files-tests/shelf.md")

    // MARK: The document of the page

    @Test("The page and the shelf can show different documents of one session")
    func ownDocument() async {
        let session = ShelfMarkdownSession(documentLoader: GatedShelfDocumentLoader())
        await session.load(session.prepareLoad(Self.shelf))
        let state = WorkspaceFilesState()
        #expect(state.documentID == nil)
        #expect(!state.isOpening)

        await state.open(Self.first, in: session)
        #expect(state.documentID == Self.first.path)
        #expect(session.selectedDocumentID == Self.shelf.path)

        session.selectDocument(Self.shelf.path)
        #expect(state.documentID == Self.first.path)
    }

    @Test("The next file replaces the last one, and one with unsaved text stays open")
    func browsing() async {
        let session = ShelfMarkdownSession(documentLoader: GatedShelfDocumentLoader())
        let state = WorkspaceFilesState()
        await state.open(Self.first, in: session)
        await state.open(Self.second, in: session)
        #expect(session.documents.map(\.id) == [Self.second.path])

        session.updateContent("unsaved", ofDocument: Self.second.path)
        await state.open(Self.first, in: session)
        #expect(session.documents.map(\.id) == [Self.second.path, Self.first.path])
        #expect(session.document(withID: Self.second.path)?.content == "unsaved")
    }

    @Test("The last document stays on the page until the next one is there")
    func noBlankPage() async {
        let loader = GatedShelfDocumentLoader(holding: [Self.second.path])
        let session = ShelfMarkdownSession(documentLoader: loader)
        let state = WorkspaceFilesState()
        await state.open(Self.first, in: session)

        let opening = Task { await state.open(Self.second, in: session) }
        #expect(await filesTestEventually { await loader.isWaiting(for: Self.second.path) })
        #expect(state.selectedPath == Self.second.path)
        #expect(state.documentID == Self.first.path)
        #expect(state.isOpening)

        await loader.release(Self.second.path)
        await opening.value
        #expect(state.documentID == Self.second.path)
        #expect(!state.isOpening)
    }

    @Test("The last click wins, also when its file is read first")
    func lastClickWins() async {
        let loader = GatedShelfDocumentLoader(holding: [Self.first.path])
        let session = ShelfMarkdownSession(documentLoader: loader)
        let state = WorkspaceFilesState()
        let slow = Task { await state.open(Self.first, in: session) }
        #expect(await filesTestEventually { await loader.isWaiting(for: Self.first.path) })
        await state.open(Self.second, in: session)
        await loader.release(Self.first.path)
        await slow.value
        #expect(state.documentID == Self.second.path)
        #expect(session.documents.map(\.id) == [Self.second.path])
    }

    @Test("A file that is open in the shelf shows at once, with its unsaved text")
    func openInShelf() async {
        let loader = GatedShelfDocumentLoader()
        let session = ShelfMarkdownSession(documentLoader: loader)
        await session.load(session.prepareLoad(Self.shelf))
        session.updateContent("one text", ofDocument: Self.shelf.path)
        let state = WorkspaceFilesState()
        await state.open(Self.shelf, in: session)
        #expect(state.documentID == Self.shelf.path)
        #expect(session.document(withID: Self.shelf.path)?.content == "one text")

        // Leaving it on the page does not close it in the shelf.
        await state.open(Self.first, in: session)
        #expect(session.document(withID: Self.shelf.path) != nil)
    }

    @Test("Closing the document in the shelf takes it off the page")
    func closedElsewhere() async {
        let session = ShelfMarkdownSession(documentLoader: GatedShelfDocumentLoader())
        let state = WorkspaceFilesState()
        await state.open(Self.first, in: session)
        state.documentsChanged(in: session)
        #expect(state.documentID == Self.first.path)

        session.closeDocument(Self.first.path)
        state.documentsChanged(in: session)
        #expect(state.documentID == nil)
        #expect(state.selectedPath == nil)
        #expect(!state.isOpening)
    }

    @Test("Each workspace remembers its own page")
    func perWorkspace() async {
        let store = WorkspaceFilesStore()
        let one = UUID(), two = UUID()
        await store.state(for: one).open(
            Self.first, in: ShelfMarkdownSession(documentLoader: GatedShelfDocumentLoader())
        )
        #expect(store.state(for: one).documentID == Self.first.path)
        #expect(store.state(for: two).documentID == nil)
        #expect(store.state(for: one) === store.state(for: one))
    }

    // MARK: The line over a document

    @Test("The line offers Save for unsaved text, then Done, and nothing for what cannot be saved")
    func action() {
        var document = WorkspaceFilesFixture.document(Self.first.path, kind: .markdown)
        var mode = WorkspaceDocumentMode(for: document)
        #expect(mode.viewMode == .preview)
        #expect(mode.action(for: document) == nil)

        mode.startEditing()
        #expect(mode.viewMode == .source)
        #expect(mode.action(for: document) == .done)
        document.content = "changed"
        #expect(mode.action(for: document) == .save)
        #expect(mode.isEditing)

        document.savedContent = document.content
        mode.stopEditing(document.kind)
        #expect(mode.viewMode == .preview)
        #expect(mode.action(for: document) == nil)

        document.content = "again"
        document.errorMessage = "Could not read"
        #expect(mode.action(for: document) == nil)
        #expect(WorkspaceDocumentMode(for: WorkspaceFilesFixture.document("/tmp/a.txt")).viewMode == .source)
    }

    @Test("A document with unsaved text opens where the person was writing")
    func unsavedOpensInEditor() {
        var document = WorkspaceFilesFixture.document(Self.first.path, kind: .markdown)
        document.content = "changed"
        let mode = WorkspaceDocumentMode(for: document)
        #expect(mode.isEditing)
        #expect(mode.viewMode == .source)
    }

    @Test("A large file keeps its editor after a save, also when the person came back to it")
    func largeFileKeepsItsEditor() {
        var document = WorkspaceFilesFixture.document(Self.first.path, kind: .markdown)
        document.isLargePreview = true
        #expect(document.pausesLargePreview(isAllowed: WorkspaceDocumentMode(for: document).allowsLargePreview))

        document.content = "changed"
        let mode = WorkspaceDocumentMode(for: document)
        document.savedContent = document.content
        #expect(!document.pausesLargePreview(isAllowed: mode.allowsLargePreview))
    }

    @Test("⌘S is the page's while the keyboard is in it, and otherwise only with nothing in focus")
    func saveKey() {
        let page = CGRect(x: 0, y: 0, width: 600, height: 500)
        func isForPage(_ focus: CGRect?, unsaved: Bool) -> Bool {
            WorkspaceFilesSaveKeyRule.isForPage(focus: focus, page: page, hasUnsavedText: unsaved)
        }
        let inPage = CGRect(x: 250, y: 0, width: 350, height: 450), inShelf = CGRect(x: 610, y: 0, width: 400, height: 450)
        #expect(isForPage(inPage, unsaved: true))
        #expect(isForPage(inPage, unsaved: false))
        #expect(!isForPage(inShelf, unsaved: true))
        #expect(isForPage(nil, unsaved: true))
        #expect(!isForPage(nil, unsaved: false))
    }

    @Test("Under a shelf that has the whole window the page never takes ⌘S, whatever has the keyboard",
          arguments: [false, true])
    func saveKeyUnderTheShelf(isTextFocused: Bool) throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let page = WorkspaceFilesSaveKeyView(frame: content.bounds)
        // The text of the shelf, over the page.
        let text = NSTextView(frame: NSRect(x: 100, y: 100, width: 300, height: 200))
        [page, text].forEach(content.addSubview)
        window.contentView = content
        defer { window.contentView = nil }
        #expect(window.makeFirstResponder(isTextFocused ? text : nil))

        var saves = 0
        page.hasUnsavedText = { true }
        page.onSave = { saves += 1 }
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1
        ))
        page.isCovered = true
        #expect(!page.takes(key))
        #expect(saves == 0)

        // The same key, once the page is in sight again.
        page.isCovered = false
        #expect(page.takes(key))
        #expect(saves == 1)
    }

    @Test("The tree keeps a width that leaves room for a document", arguments: [
        (242.0, 1_100.0, 242.0), (900.0, 1_100.0, 420.0), (10.0, 1_100.0, 200.0), (400.0, 520.0, 240.0)
    ])
    func treeWidth(wanted: CGFloat, pageWidth: CGFloat, expected: CGFloat) {
        #expect(WorkspaceFilesLayout.treeWidth(wanted, pageWidth: pageWidth) == expected)
    }

    // MARK: On screen

    @Test("A tab shows its own document while another one is selected, and waits quietly for one that is not there")
    func documentTab() async throws {
        let loader = GatedShelfDocumentLoader()
        await loader.setContent("the text of the tab", of: Self.first.path)
        let session = ShelfMarkdownSession(documentLoader: loader)
        await session.load(session.prepareLoad(Self.shelf))

        let host = NSHostingView(rootView: WorkspaceDocumentTab(session: session, documentID: Self.first.path)
            .frame(width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        #expect(Self.texts(in: host).isEmpty)

        await session.loadInBackground(Self.first)
        let shown = await filesTestEventually {
            host.layoutSubtreeIfNeeded()
            return Self.texts(in: host).contains { $0.contains("the text of the tab") }
        }
        #expect(shown)
        #expect(session.selectedDocumentID == Self.shelf.path)
    }

    /// Views can still ask for their models after a test.
    private static var retained: [Any] = []

    @Test("The find field takes the keyboard only while the page is in sight", arguments: [false, true])
    func findFieldUnderTheShelf(isCovered: Bool) async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let workspace = Workspace(name: "Files", primaryPath: "/tmp/files-tests/not-there")
        container.mainContext.insert(workspace)
        try container.mainContext.save()
        let session = ShelfMarkdownSession(documentLoader: GatedShelfDocumentLoader())
        let host = NSHostingView(rootView: WorkspaceFilesPage(
            workspace: workspace, session: session, files: WorkspaceFilesStore()
        )
        .environment(\.isCoveredByShelf, isCovered)
        .modelContainer(container)
        .frame(width: 900, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        Self.retained.append(contentsOf: [container, host] as [Any])
        defer { window.contentView = nil }

        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Find a file" { return field }
            return view.subviews.lazy.compactMap(field(in:)).first
        }
        #expect(await filesTestEventually {
            host.layoutSubtreeIfNeeded()
            return field(in: host) != nil
        })
        let accepts = await filesTestEventually {
            host.layoutSubtreeIfNeeded()
            return field(in: host)?.acceptsFirstResponder == !isCovered
        }
        #expect(accepts)
    }

    private static func texts(in view: NSView) -> [String] {
        ((view as? NSTextView).map { [$0.string] } ?? []) + view.subviews.flatMap(texts(in:))
    }
}
