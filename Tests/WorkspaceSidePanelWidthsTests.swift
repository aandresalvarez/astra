import CoreGraphics
import Testing
import ASTRAModels
@testable import ASTRA

@Suite("Widths of Details and the shelf")
struct WorkspaceSidePanelWidthsTests {
    private typealias Widths = WorkspaceSidePanelWidths

    private func request(
        details: Bool = true, shelf: Bool = true, last: WorkspaceSidePanel = .shelf, width: CGFloat? = 500, browser: Bool = false
    ) -> WorkspaceSidePanelRequest {
        WorkspaceSidePanelRequest(
            wantsDetails: details, wantsShelf: shelf, lastOpened: last, shelfWidth: width, hasBrowserTab: browser
        )
    }

    @Test("Nothing open takes nothing")
    func nothing() {
        #expect(Widths.resolve(available: 1_400, request: request(details: false, shelf: false)).total == 0)
        #expect(Widths.resolve(available: 0, request: request()).total == 0)
    }

    @Test("Both show side by side when there is room")
    func both() {
        let widths = Widths.resolve(available: 1_400, request: request())
        #expect(widths.details == 264)
        #expect(widths.shelf == 500)
        #expect(widths.total == 764)
    }

    @Test("The shelf gets narrow before a panel goes")
    func shelfGivesWay() {
        let widths = Widths.resolve(available: 1_100, request: request())
        #expect(widths.showsDetails)
        #expect(widths.shelf == 416)
        #expect(1_100 - widths.total == 420)
    }

    @Test("Without room for both the one that was opened last shows, and the other comes back")
    func lastOpenedShows() {
        let limit: CGFloat = 264 + 360 + 420
        for last in [WorkspaceSidePanel.details, .shelf] {
            let narrow = Widths.resolve(available: limit - 1, request: request(last: last))
            #expect(narrow.showsDetails == (last == .details))
            #expect(narrow.showsShelf == (last == .shelf))
            let wide = Widths.resolve(available: limit, request: request(last: last))
            #expect(wide.showsDetails && wide.showsShelf)
        }
    }

    @Test("A panel that is alone shows in any window")
    func alone() {
        #expect(Widths.resolve(available: 500, request: request(shelf: false, last: .shelf)).showsDetails)
        #expect(Widths.resolve(available: 500, request: request(details: false, last: .details)).shelf == 360)
    }

    @Test("Beside a browser tab the conversation keeps 520, and gives it up before a panel goes")
    func browser() {
        #expect(Widths.resolve(available: 1_000, request: request(details: false, width: 900)).shelf == 580)
        #expect(Widths.resolve(available: 1_000, request: request(details: false, width: 900, browser: true)).shelf == 480)
        let both = Widths.resolve(available: 1_044, request: request(browser: true))
        #expect(both.showsDetails)
        #expect(both.shelf == 360)
    }

    @Test("The preview of App Studio keeps its own minimum")
    func preview() {
        var request = request(details: false, width: 100)
        #expect(Widths.resolve(available: 1_400, request: request).shelf == 360)
        request.hasPreviewTab = true
        #expect(Widths.resolve(available: 1_400, request: request).shelf == 400)
    }

    @Test("A shelf without a width of its own takes a part of the window")
    func firstWidth() {
        #expect(Widths.firstShelfWidth(available: 700) == 360)
        #expect(Widths.firstShelfWidth(available: 1_200) == 480)
        #expect(Widths.firstShelfWidth(available: 3_000) == 620)
        #expect(Widths.resolve(available: 1_200, request: request(details: false, width: nil)).shelf == 480)
    }

    @Test("A stored width that makes no sense is corrected")
    func limits() {
        #expect(Widths.resolve(available: 4_000, request: request(details: false, width: 5_000)).shelf == 1_180)
        #expect(Widths.resolve(available: 1_400, request: request(details: false, width: -20)).shelf == 360)
        #expect(Widths.resolve(available: 1_400, request: request(details: false, width: .nan)).shelf == 360)
    }

    @Test("Details have the width of their column")
    @MainActor
    func detailsWidth() {
        #expect(Widths.detailsWidth == TaskDetailsColumn.width)
    }

    @Test("The first width comes from the one the browser or the files had, and those stay")
    @MainActor
    func store() {
        #expect(WorkspaceShelfWidthStore(defaults: InMemoryDefaults()).width == nil)
        #expect(WorkspaceShelfWidthStore(defaults: InMemoryDefaults([AppStorageKeys.markdownShelfWidth: 540.0])).width == 540)

        let defaults = InMemoryDefaults([
            AppStorageKeys.browserShelfWidth: 700.0, AppStorageKeys.markdownShelfWidth: 540.0
        ])
        let store = WorkspaceShelfWidthStore(defaults: defaults)
        #expect(store.width == 700)
        store.setWidth(610)
        #expect(WorkspaceShelfWidthStore(defaults: defaults).width == 610)
        #expect(defaults.double(forKey: AppStorageKeys.browserShelfWidth) == 700)
        #expect(defaults.double(forKey: AppStorageKeys.markdownShelfWidth) == 540)
    }

    @Test("Only an open task keeps its full width beside a panel")
    func layoutMode() {
        let open = WorkspaceSidePanelWidths(details: 264, shelf: 400)
        #expect(WorkspaceSidePanelLayoutMode.resolve(sidePanels: open, detailPresentation: .existingTask) == .compositedCanvas)
        #expect(WorkspaceSidePanelLayoutMode.resolve(sidePanels: open, detailPresentation: .workspaceHome) == .dockedCanvas)
        #expect(WorkspaceSidePanelLayoutMode.resolve(sidePanels: .init(), detailPresentation: .existingTask) == .detailOnly)
        // Both panels come off the width that the transcript can use.
        let mode = WorkspaceSidePanelLayoutMode.compositedCanvas
        #expect(mode.detailProposalWidth(availableWidth: 1_200, panelWidth: open.total) == 1_200)
        #expect(mode.detailUnobscuredWidth(availableWidth: 1_200, panelWidth: open.total) == 536)
    }
}
