import Testing
@testable import ASTRA

@Suite("The tabs of a shelf")
struct WorkspaceShelfTabsTests {
    private static let a = WorkspaceShelfTab.document("/example/a.md")
    private static let b = WorkspaceShelfTab.document("/example/b.md")

    private func shelf(_ tabs: WorkspaceShelfTab...) -> WorkspaceShelfTabs {
        var shelf = WorkspaceShelfTabs()
        tabs.forEach { shelf.open($0) }
        return shelf
    }

    // MARK: Showing and hiding

    @Test("An empty shelf opens with New tab, which is no canvas item")
    func emptyShelf() {
        var shelf = WorkspaceShelfTabs()
        #expect(!shelf.isOpen)
        shelf.show()
        #expect(shelf.isOpen)
        #expect(shelf.tabs == [.start])
        #expect(shelf.selected == .start)
        #expect(shelf.canvasItem == nil)
    }

    @Test("Hiding the shelf keeps the tabs and the selected one")
    func hideKeepsTabs() {
        var shelf = shelf(.files, .browser, .plan)
        shelf.select(.browser)
        shelf.hide()
        #expect(shelf.canvasItem == nil)
        #expect(shelf.tabs == [.files, .browser, .plan])
        shelf.show()
        #expect(shelf.canvasItem == .browser)
    }

    // MARK: Opening

    @Test("New tab becomes what the person opens in it")
    func openFromStart() {
        var shelf = WorkspaceShelfTabs()
        shelf.show()
        shelf.open(.files)
        #expect(shelf.tabs == [.files])
        shelf.open(.start)
        shelf.open(.browser)
        #expect(shelf.tabs == [.files, .browser])
        #expect(shelf.selected == .browser)
    }

    @Test("New tab keeps its place in the row")
    func openFromStartInTheMiddle() {
        var shelf = shelf(.files, .start)
        shelf.select(.files)
        shelf.open(.browser)
        #expect(shelf.tabs == [.files, .start, .browser])
        shelf.select(.start)
        shelf.open(.plan)
        #expect(shelf.tabs == [.files, .plan, .browser])
    }

    @Test("What is open is selected and not opened twice")
    func openTwice() {
        var shelf = shelf(.files, .browser)
        shelf.open(.files)
        #expect(shelf.tabs == [.files, .browser])
        #expect(shelf.selected == .files)

        shelf.open(.start)
        shelf.open(.browser)
        #expect(shelf.tabs == [.files, .browser])
        #expect(shelf.selected == .browser)
    }

    @Test("Opening something shows a hidden shelf")
    func openShows() {
        var shelf = shelf(.files)
        shelf.hide()
        shelf.open(.browser)
        #expect(shelf.isOpen)
        #expect(shelf.canvasItem == .browser)
    }

    @Test("Selecting a tab that is not there changes nothing")
    func selectMissing() {
        var shelf = shelf(.files)
        shelf.select(.plan)
        #expect(shelf.selected == .files)
    }

    // MARK: Closing

    @Test("The next tab takes the place of the selected one, and the last one the place before")
    func closeSelected() {
        var shelf = shelf(.files, .browser, .plan)
        shelf.select(.browser)
        shelf.close([.browser])
        #expect(shelf.selected == .plan)
        shelf.close([.plan])
        #expect(shelf.selected == .files)
    }

    @Test("Closing another tab keeps the selected one")
    func closeOther() {
        var shelf = shelf(.files, .browser, .plan)
        shelf.close([.files])
        #expect(shelf.tabs == [.browser, .plan])
        #expect(shelf.selected == .plan)
    }

    @Test("The shelf closes with its last tab")
    func closeLast() {
        var shelf = shelf(.files)
        shelf.close([.files])
        #expect(shelf.tabs.isEmpty)
        #expect(shelf.selected == nil)
        #expect(!shelf.isOpen)
    }

    @Test("Close other tabs selects the one that stays")
    func closeOthers() {
        var shelf = shelf(.files, .browser, .plan)
        shelf.close(shelf.tabs.filter { $0 != .files })
        #expect(shelf.tabs == [.files])
        #expect(shelf.selected == .files)
        #expect(shelf.isOpen)
    }

    // MARK: Documents

    @Test("A document that the session opens gets a tab, and the person keeps the selection")
    func reconcileAdds() {
        var shelf = shelf(.files)
        shelf.reconcile(documents: ["/example/a.md", "/example/b.md"])
        #expect(shelf.tabs == [.files, Self.a, Self.b])
        #expect(shelf.selected == .files)
    }

    @Test("A document that the session opens does not open the shelf")
    func reconcileKeepsHidden() {
        var shelf = WorkspaceShelfTabs()
        shelf.reconcile(documents: ["/example/a.md"])
        #expect(!shelf.isOpen)
        shelf.show()
        #expect(shelf.tabs == [Self.a])
        #expect(shelf.selected == Self.a)
    }

    @Test("A document that the session drops loses its tab")
    func reconcileRemoves() {
        var shelf = shelf(.files)
        shelf.reconcile(documents: ["/example/a.md", "/example/b.md"])
        shelf.select(Self.a)
        shelf.reconcile(documents: ["/example/b.md"])
        #expect(shelf.tabs == [.files, Self.b])
        #expect(shelf.selected == Self.b)
    }

    @Test("The order of the tabs stays when the session has another one")
    func reconcileKeepsOrder() {
        var shelf = WorkspaceShelfTabs()
        shelf.reconcile(documents: ["/example/a.md"])
        shelf.open(.browser)
        shelf.reconcile(documents: ["/example/b.md", "/example/a.md"])
        #expect(shelf.tabs == [Self.a, .browser, Self.b])
    }

    @Test("A file that is still being read keeps its tab")
    func pendingDocument() {
        var shelf = shelf(.files)
        shelf.openDocument("/example/a.md", isLoaded: false)
        #expect(shelf.selectedPendingDocument == "/example/a.md")
        shelf.reconcile(documents: [])
        #expect(shelf.selected == Self.a)

        shelf.reconcile(documents: ["/example/a.md"])
        #expect(shelf.selectedPendingDocument == nil)
        shelf.reconcile(documents: [])
        #expect(shelf.tabs == [.files])
    }

    @Test("A file whose tab closes while it is read is forgotten")
    func closePendingDocument() {
        var shelf = shelf(.files)
        shelf.openDocument("/example/a.md", isLoaded: false)
        shelf.close([Self.a])
        #expect(shelf.pendingDocuments.isEmpty)
        #expect(shelf.selected == .files)
    }

    @Test("Documents count as the item Files, and the item Files opens the tree")
    func canvasItems() {
        #expect(Self.a.canvasItem == .markdown)
        #expect(WorkspaceShelfTab(canvasItem: .markdown) == .files)
        for item in [WorkspaceCanvasItem.plan, .markdown, .browser, .query, .appPreview] {
            #expect(WorkspaceShelfTab(canvasItem: item).canvasItem == item)
        }
    }

    // MARK: Taken away

    @Test("Only the kind that was taken away loses its tabs")
    func drop() {
        var shelf = shelf(.files, .browser, .query)
        shelf.drop(.query)
        #expect(shelf.tabs == [.files, .browser])
        #expect(shelf.isOpen)
        shelf.drop(.plan)
        #expect(shelf.tabs == [.files, .browser])
    }

    @Test("App Studio leaves the shelf as it found it")
    func previewRestores() {
        var open = shelf(.files, .browser)
        open.select(.files)
        open.open(.appPreview)
        open.drop(.appPreview)
        #expect(open.selected == .files)
        #expect(open.isOpen)

        var hidden = shelf(.files, .browser)
        hidden.hide()
        hidden.open(.appPreview)
        #expect(hidden.canvasItem == .appPreview)
        hidden.drop(.appPreview)
        #expect(hidden.tabs == [.files, .browser])
        #expect(!hidden.isOpen)
    }

    @Test("A tab that the person chose beside the preview stays on screen")
    func previewKeepsChoice() {
        var shelf = shelf(.files)
        shelf.hide()
        shelf.open(.appPreview)
        shelf.open(.browser)
        shelf.drop(.appPreview)
        #expect(shelf.selected == .browser)
        #expect(shelf.isOpen)
    }
}
