import Foundation
import Testing
@testable import ASTRA

@Suite("The details and the shelves of a window")
@MainActor
struct WorkspaceShelfPanelModelTests {
    private let one = ShelfFilesOwner.ephemeral(UUID())
    private let two = ShelfFilesOwner.ephemeral(UUID())
    private let page = UUID()

    private func makeModel(_ defaults: InMemoryDefaults = InMemoryDefaults()) -> RightPanelPresentationModel {
        RightPanelPresentationModel(defaults: defaults)
    }

    @Test("The active item follows from the selected tab, in each workspace apart")
    func activeItem() {
        let model = makeModel()
        model.openShelfItem(.browser, in: one, newPage: { page })
        #expect(model.shelf(of: one).canvasItem == .browser)
        #expect(model.shelf(of: two).canvasItem == nil)

        model.openShelfItem(.markdown, in: two, newPage: { nil })
        model.hideShelf(of: two)
        #expect(model.shelf(of: one).canvasItem == .browser)
        #expect(model.shelf(of: two).tabs == [.files])
        #expect(!model.shelf(of: two).isOpen)
    }

    @Test("The browser is the page that was seen last, and a new one only without any")
    func browserItem() {
        let model = makeModel()
        let first = UUID(), second = UUID()
        var made = [first]
        let newPage = { made.popLast() }
        model.openShelfItem(.browser, in: one, newPage: newPage)
        #expect(model.shelf(of: one).selected == .page(first))
        model.openShelfTab(.page(second), in: one)
        model.selectShelfTab(.page(first), in: one)
        model.openShelfTab(.files, in: one)

        model.openShelfItem(.browser, in: one, newPage: newPage)
        #expect(model.shelf(of: one).selected == .page(first))
        #expect(model.shelf(of: one).tabs == [.page(first), .page(second), .files])

        // Nobody makes a page here, so nothing opens.
        model.openShelfItem(.browser, in: two, newPage: newPage)
        #expect(!model.shelf(of: two).isOpen)
    }

    @Test("A page that opens or closes by itself leaves a hidden shelf hidden")
    func pagesByThemselves() {
        let model = makeModel()
        let opener = UUID(), opened = UUID()
        model.openShelfTab(.page(opener), in: one)
        model.hideShelf(of: one)
        model.setDetailsShown(true)
        model.openShelfPage(opened, from: opener, in: one)
        #expect(model.shelf(of: one).tabs == [.page(opener), .page(opened)])
        #expect(!model.shelf(of: one).isOpen)
        #expect(model.lastOpenedPanel == .details)
        model.closeShelfPage(opened, in: one)
        #expect(model.shelf(of: one).tabs == [.page(opener)])
        #expect(model.shelf(of: one).selected == .page(opener))
    }

    @Test("Without a workspace there is no shelf")
    func noOwner() {
        let model = makeModel()
        model.openShelfTab(.files, in: one)
        #expect(model.shelf(of: nil) == WorkspaceShelfTabs())
        #expect(!model.hasAnyPanelPresented(hasWorkspace: false, hasOpenTask: false, shelfOwner: nil))
    }

    @Test("Details and the shelf are open together")
    func together() {
        let model = makeModel()
        model.setDetailsShown(true)
        model.openShelfItem(.browser, in: one, newPage: { page })
        #expect(model.showsDetails(hasOpenTask: true))
        model.setDetailsShown(true)
        #expect(model.shelf(of: one).canvasItem == .browser)
    }

    @Test("The panel that was opened last is known")
    func lastOpened() {
        let model = makeModel()
        model.setDetailsShown(true)
        #expect(model.lastOpenedPanel == .details)
        model.showShelf(of: one)
        #expect(model.lastOpenedPanel == .shelf)
        model.setDetailsShown(true)
        model.openShelfDocument("/example/a.md", isLoaded: true, in: one)
        #expect(model.lastOpenedPanel == .shelf)
        model.setDetailsShown(true)
        model.reconcileShelfDocuments(["/example/a.md", "/example/b.md"], in: one)
        #expect(model.lastOpenedPanel == .details)
    }

    @Test("New tab counts as an open panel")
    func startCounts() {
        let model = makeModel()
        model.setDetailsShown(false)
        model.showShelf(of: one)
        #expect(model.shelf(of: one).canvasItem == nil)
        #expect(model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: one))
        #expect(!model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: two))
    }

    @Test("The whole window ends with the shelf")
    func wide() {
        let model = makeModel()
        model.openShelfItem(.browser, in: one, newPage: { page })
        model.setShelfWide(true)
        model.openShelfTab(.files, in: one)
        #expect(model.isShelfWide)
        model.hideShelf(of: one)
        #expect(!model.isShelfWide)

        model.showShelf(of: one)
        model.setShelfWide(true)
        model.closeShelfTabs([.page(page)], in: one)
        #expect(model.isShelfWide)
        model.closeShelfTabs([.files], in: one)
        #expect(!model.isShelfWide)
    }

    @Test("A shelf that gets the whole window is the panel that stays in a narrow one")
    func wideShelfWasOpenedLast() {
        let model = makeModel()
        model.openShelfItem(.browser, in: one, newPage: { page })
        model.setDetailsShown(true)
        model.setShelfWide(false)
        #expect(model.lastOpenedPanel == .details)
        model.setShelfWide(true)
        #expect(model.lastOpenedPanel == .shelf)
    }

    @Test("The preview leaves every workspace, and nothing else does")
    func previewEverywhere() {
        let model = makeModel()
        model.openShelfItem(.browser, in: one, newPage: { page })
        model.openShelfItem(.appPreview, in: one, newPage: { nil })
        model.openShelfItem(.appPreview, in: two, newPage: { nil })
        model.dropAppPreviewTabs()
        #expect(model.shelf(of: one).tabs == [.page(page)])
        #expect(model.shelf(of: one).canvasItem == .browser)
        #expect(!model.shelf(of: two).isOpen)
    }

    @Test("A removed workspace leaves nothing behind")
    func forget() {
        let model = makeModel()
        model.openShelfItem(.browser, in: one, newPage: { page })
        model.setShelfWide(true)
        model.forgetShelf(of: one)
        #expect(model.shelves.isEmpty)
        #expect(!model.isShelfWide)
    }
}
