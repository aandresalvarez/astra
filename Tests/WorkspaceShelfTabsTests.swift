import Foundation
import Testing
@testable import ASTRA

@Suite("The tabs of a shelf")
struct WorkspaceShelfTabsTests {
    private static let a = WorkspaceShelfTab.document("/example/a.md")
    private static let b = WorkspaceShelfTab.document("/example/b.md")
    private static let page = WorkspaceShelfTab.page(UUID())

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
        var shelf = shelf(.files, Self.page, .plan)
        shelf.select(Self.page)
        shelf.hide()
        #expect(shelf.canvasItem == nil)
        #expect(shelf.tabs == [.files, Self.page, .plan])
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
        shelf.open(Self.page)
        #expect(shelf.tabs == [.files, Self.page])
        #expect(shelf.selected == Self.page)
    }

    @Test("New tab keeps its place in the row")
    func openFromStartInTheMiddle() {
        var shelf = shelf(.files, .start)
        shelf.select(.files)
        shelf.open(Self.page)
        #expect(shelf.tabs == [.files, .start, Self.page])
        shelf.select(.start)
        shelf.open(.plan)
        #expect(shelf.tabs == [.files, .plan, Self.page])
    }

    @Test("What is open is selected and not opened twice")
    func openTwice() {
        var shelf = shelf(.files, Self.page)
        shelf.open(.files)
        #expect(shelf.tabs == [.files, Self.page])
        #expect(shelf.selected == .files)

        shelf.open(.start)
        shelf.open(Self.page)
        #expect(shelf.tabs == [.files, Self.page])
        #expect(shelf.selected == Self.page)
    }

    @Test("Opening something shows a hidden shelf")
    func openShows() {
        var shelf = shelf(.files)
        shelf.hide()
        shelf.open(Self.page)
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
        var shelf = shelf(.files, Self.page, .plan)
        shelf.select(Self.page)
        shelf.close([Self.page])
        #expect(shelf.selected == .plan)
        shelf.close([.plan])
        #expect(shelf.selected == .files)
    }

    @Test("Closing another tab keeps the selected one")
    func closeOther() {
        var shelf = shelf(.files, Self.page, .plan)
        shelf.close([.files])
        #expect(shelf.tabs == [Self.page, .plan])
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
        var shelf = shelf(.files, Self.page, .plan)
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
        shelf.open(Self.page)
        shelf.reconcile(documents: ["/example/b.md", "/example/a.md"])
        #expect(shelf.tabs == [Self.a, Self.page, Self.b])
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
        for item in [WorkspaceCanvasItem.plan, .markdown, .query, .appPreview] {
            #expect(WorkspaceShelfTab(canvasItem: item)?.canvasItem == item)
        }
        // Which page it is, only the shelf knows.
        #expect(Self.page.canvasItem == .browser)
        #expect(WorkspaceShelfTab(canvasItem: .browser) == nil)
    }

    // MARK: Pages

    @Test("A page that a link opens stands beside the page it came from, on screen")
    func openedPage() {
        let opener = UUID(), opened = UUID()
        var shelf = shelf(.page(opener), .files)
        shelf.select(.page(opener))
        shelf.openPage(opened, from: opener)
        #expect(shelf.tabs == [.page(opener), .page(opened), .files])
        #expect(shelf.selected == .page(opened))

        // The person comes back to the page with the link, and not to the next tab.
        shelf.close([.page(opened)])
        #expect(shelf.selected == .page(opener))
    }

    @Test("A page in the background takes neither the selection nor the screen")
    func openedInBackground() {
        let opener = UUID(), opened = UUID()
        var shelf = shelf(.page(opener), .files)
        shelf.hide()
        shelf.openPage(opened, from: opener)
        #expect(shelf.tabs == [.page(opener), .page(opened), .files])
        #expect(shelf.selected == .files)
        #expect(!shelf.isOpen)
        shelf.openPage(opened, from: opener)
        #expect(shelf.tabs.count == 3)
    }

    @Test("Without the page it came from, an opened page closes like any other tab")
    func openerIsGone() {
        let opener = UUID(), opened = UUID()
        var shelf = shelf(.page(opener), .files)
        shelf.select(.page(opener))
        shelf.openPage(opened, from: opener)
        shelf.close([.page(opener)])
        #expect(shelf.selected == .page(opened))
        shelf.close([.page(opened)])
        #expect(shelf.selected == .files)
    }

    @Test("The last page is the one that was on screen last")
    func lastPage() {
        let first = UUID(), second = UUID()
        var shelf = shelf(.files)
        #expect(shelf.lastPage == nil)
        #expect(!shelf.hasBrowser)
        shelf.open(.page(first))
        shelf.open(.page(second))
        shelf.select(.page(first))
        shelf.select(.files)
        #expect(shelf.lastPage == first)
        #expect(shelf.hasBrowser)
        #expect(shelf.pageIDs == [first, second])
        shelf.close([.page(first)])
        #expect(shelf.lastPage == second)
        shelf.drop(.browser)
        #expect(shelf.lastPage == nil)
        #expect(shelf.tabs == [.files])
    }

    // MARK: Taken away

    @Test("Only the kind that was taken away loses its tabs")
    func drop() {
        var shelf = shelf(.files, Self.page, .query)
        shelf.drop(.query)
        #expect(shelf.tabs == [.files, Self.page])
        #expect(shelf.isOpen)
        shelf.drop(.plan)
        #expect(shelf.tabs == [.files, Self.page])
    }

    @Test("App Studio leaves the shelf as it found it")
    func previewRestores() {
        var open = shelf(.files, Self.page)
        open.select(.files)
        open.open(.appPreview)
        open.drop(.appPreview)
        #expect(open.selected == .files)
        #expect(open.isOpen)

        var hidden = shelf(.files, Self.page)
        hidden.hide()
        hidden.open(.appPreview)
        #expect(hidden.canvasItem == .appPreview)
        hidden.drop(.appPreview)
        #expect(hidden.tabs == [.files, Self.page])
        #expect(!hidden.isOpen)
    }

    @Test("A tab that the person chose beside the preview stays on screen")
    func previewKeepsChoice() {
        var shelf = shelf(.files)
        shelf.hide()
        shelf.open(.appPreview)
        shelf.open(Self.page)
        shelf.drop(.appPreview)
        #expect(shelf.selected == Self.page)
        #expect(shelf.isOpen)
    }
}
