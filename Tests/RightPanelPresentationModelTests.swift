import Foundation
import Testing
@testable import ASTRA

/// The single owner of the panels at the right. `WorkspaceShellNavigationTests`
/// has what the details of a task keep, `WorkspaceShelfPanelModelTests` the
/// shelf. Here is what the workspace bar reads, and that one panel leaves the
/// other alone.
@MainActor
@Suite("RightPanelPresentationModel")
struct RightPanelPresentationModelTests {
    @Test("Details take room from the page only with a workspace and an open task")
    func detailsTakeRoom() {
        let model = RightPanelPresentationModel(defaults: InMemoryDefaults())
        #expect(!model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: true, shelfOwner: nil))

        model.setDetailsShown(true)
        #expect(model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: true, shelfOwner: nil))
        #expect(!model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: nil))
        #expect(!model.hasAnyPanelPresented(hasWorkspace: false, hasOpenTask: true, shelfOwner: nil))
    }

    @Test("Hiding one panel leaves the other as it is")
    func panelsAreIndependent() {
        let owner = ShelfFilesOwner.ephemeral(UUID())
        let model = RightPanelPresentationModel(defaults: InMemoryDefaults())
        model.setDetailsShown(true)
        model.openShelfTab(.files, in: owner)

        model.hideShelf(of: owner)
        #expect(model.showsDetails(hasOpenTask: true))

        model.showShelf(of: owner)
        model.setDetailsShown(false)
        #expect(model.shelf(of: owner).isOpen)
        #expect(model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: true, shelfOwner: owner))
    }
}
