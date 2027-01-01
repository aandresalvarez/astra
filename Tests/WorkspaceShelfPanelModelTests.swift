import Foundation
import Testing
@testable import ASTRA

@Suite("The right side with workspace navigation")
@MainActor
struct WorkspaceShelfPanelModelTests {
    private let one = ShelfFilesOwner.ephemeral(UUID())
    private let two = ShelfFilesOwner.ephemeral(UUID())
    private let page = UUID()

    private func makeModel(_ defaults: InMemoryDefaults = InMemoryDefaults()) -> RightPanelPresentationModel {
        let model = RightPanelPresentationModel(defaults: defaults)
        model.setUsesShelfTabs(true)
        return model
    }

    @Test("The active item follows from the selected tab, in each workspace apart")
    func activeItem() {
        let model = makeModel()
        model.presentCanvas(.browser, in: one, newPage: { page })
        #expect(model.activeCanvasItem(in: one) == .browser)
        #expect(model.activeCanvasItem(in: two) == nil)
        #expect(model.activeCanvasItem(in: nil) == nil)

        model.presentCanvas(.markdown, in: two)
        model.hideShelf(of: two)
        #expect(model.activeCanvasItem(in: one) == .browser)
        #expect(model.shelf(of: two).tabs == [.files])
        #expect(!model.shelf(of: two).isOpen)
    }

    @Test("The browser is the page that was seen last, and a new one only without any")
    func browserItem() {
        let model = makeModel()
        let first = UUID(), second = UUID()
        var made = [first]
        let newPage = { made.popLast() }
        model.presentCanvas(.browser, in: one, newPage: newPage)
        #expect(model.shelf(of: one).selected == .page(first))
        model.openShelfTab(.page(second), in: one)
        model.selectShelfTab(.page(first), in: one)
        model.openShelfTab(.files, in: one)

        model.presentCanvas(.browser, in: one, newPage: newPage)
        #expect(model.shelf(of: one).selected == .page(first))
        #expect(model.shelf(of: one).tabs == [.page(first), .page(second), .files])

        // Nobody makes a page here, so nothing opens.
        model.presentCanvas(.browser, in: two, newPage: newPage)
        #expect(!model.shelf(of: two).isOpen)
    }

    @Test("A page that opens or closes by itself leaves a hidden shelf hidden")
    func pagesByThemselves() {
        let model = makeModel()
        let opener = UUID(), opened = UUID()
        model.openShelfTab(.page(opener), in: one)
        model.hideShelf(of: one)
        model.presentRail()
        model.openShelfPage(opened, from: opener, in: one)
        #expect(model.shelf(of: one).tabs == [.page(opener), .page(opened)])
        #expect(!model.shelf(of: one).isOpen)
        #expect(model.lastOpenedPanel == .details)
        model.closeShelfPage(opened, in: one)
        #expect(model.shelf(of: one).tabs == [.page(opener)])
        #expect(model.shelf(of: one).selected == .page(opener))
    }

    @Test("Nothing opens without a workspace to open it in")
    func noOwner() {
        let model = makeModel()
        model.presentCanvas(.browser, in: nil, newPage: { page })
        #expect(model.shelves.isEmpty)
        #expect(model.activeCanvasItem == nil)
    }

    @Test("Details and the shelf are open together")
    func together() {
        let model = makeModel()
        model.presentRail()
        model.presentCanvas(.browser, in: one, newPage: { page })
        #expect(model.isRailPresented(hasOpenTask: true))
        model.presentRail()
        #expect(model.activeCanvasItem(in: one) == .browser)
        model.hideRailWithoutClearingCanvasItem()
        #expect(model.isRailShown)
    }

    @Test("The panel that was opened last is known")
    func lastOpened() {
        let model = makeModel()
        model.presentRail()
        #expect(model.lastOpenedPanel == .details)
        model.showShelf(of: one)
        #expect(model.lastOpenedPanel == .shelf)
        model.presentRail()
        model.openShelfDocument("/example/a.md", isLoaded: true, in: one)
        #expect(model.lastOpenedPanel == .shelf)
        model.presentRail()
        model.reconcileShelfDocuments(["/example/a.md", "/example/b.md"], in: one)
        #expect(model.lastOpenedPanel == .details)
    }

    @Test("New tab counts as an open panel")
    func startCounts() {
        let model = makeModel()
        model.dismissRail()
        model.showShelf(of: one)
        #expect(model.activeCanvasItem(in: one) == nil)
        #expect(model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: one))
        #expect(!model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: two))
    }

    @Test("Opening a task restores no remembered item")
    func noRestore() {
        let model = makeModel()
        model.dismissRail()
        let restored = model.restoreRememberedItemIfAvailable(rememberedItem: .browser, canPresent: { _ in true })
        #expect(restored == nil)
        #expect(model.shelves.isEmpty)
        #expect(model.activeCanvasItem == nil)
    }

    @Test("The whole window ends with the shelf")
    func wide() {
        let model = makeModel()
        model.presentCanvas(.browser, in: one, newPage: { page })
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
        model.presentCanvas(.browser, in: one, newPage: { page })
        model.presentRail()
        model.setShelfWide(false)
        #expect(model.lastOpenedPanel == .details)
        model.setShelfWide(true)
        #expect(model.lastOpenedPanel == .shelf)
    }

    @Test("The preview leaves every workspace, and nothing else does")
    func previewEverywhere() {
        let model = makeModel()
        model.presentCanvas(.browser, in: one, newPage: { page })
        model.presentCanvas(.appPreview, in: one)
        model.presentCanvas(.appPreview, in: two)
        model.dropAppPreviewTabs()
        #expect(model.shelf(of: one).tabs == [.page(page)])
        #expect(model.activeCanvasItem(in: one) == .browser)
        #expect(!model.shelf(of: two).isOpen)
    }

    @Test("A removed workspace leaves nothing behind")
    func forget() {
        let model = makeModel()
        model.presentCanvas(.browser, in: one, newPage: { page })
        model.setShelfWide(true)
        model.forgetShelf(of: one)
        #expect(model.shelves.isEmpty)
        #expect(!model.isShelfWide)
    }

    @Test("Without workspace navigation the shelf is one item in the place of the rail")
    func todaysNavigation() {
        let defaults = InMemoryDefaults()
        let model = RightPanelPresentationModel(defaults: defaults)
        model.presentCanvas(.browser, in: one, newPage: { page })
        #expect(model.activeCanvasItem == .browser)
        #expect(model.activeCanvasItem(in: one) == .browser)
        #expect(model.activeCanvasItem(in: nil) == .browser)
        #expect(!model.isRailShown)
        #expect(model.shelves.isEmpty)
        #expect(model.hasAnyPanelPresented(hasWorkspace: false))

        model.presentRail()
        #expect(model.activeCanvasItem == nil)
        #expect(model.isRailPresented(hasOpenTask: false))
    }

    @Test("The tabs wait for the time that workspace navigation is back")
    func switchBackAndForth() {
        let model = makeModel()
        model.presentCanvas(.browser, in: one, newPage: { page })
        model.setShelfWide(true)
        model.setUsesShelfTabs(false)
        #expect(model.activeCanvasItem(in: one) == nil)
        #expect(!model.isShelfWide)
        model.presentCanvas(.plan)
        model.setUsesShelfTabs(true)
        #expect(model.activeCanvasItem == nil)
        #expect(model.activeCanvasItem(in: one) == .browser)
    }
}
