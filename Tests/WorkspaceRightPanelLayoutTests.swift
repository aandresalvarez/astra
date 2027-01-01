import CoreGraphics
import Testing
@testable import ASTRA

@Suite("Workspace right panel layout")
struct WorkspaceRightPanelLayoutTests {
    private static let otherSurfaces: [ContentDetailPresentation] = [
        .draftTask, .workspaceHome, .workspaceAppStudio, .workspaceApp, .noWorkspace
    ]
    private static let panels: [WorkspaceSidePanelWidths] = [
        .init(shelf: 612), .init(details: 264), .init(details: 264, shelf: 420)
    ]
    // In the first window Files once hid the Run button of a new task. In the
    // last one the panels are wider than the page.
    private let windows: [CGFloat] = [1_152, 900, 480]

    @Test("Panels leave the whole composer and every other page unobscured", arguments: otherSurfaces, panels)
    func panelsReserveSpace(surface: ContentDetailPresentation, panels: WorkspaceSidePanelWidths) {
        let mode = WorkspaceSidePanelLayoutMode.resolve(sidePanels: panels, detailPresentation: surface)
        for available in windows {
            let remaining = max(0, available - panels.total)
            #expect(mode.detailProposalWidth(availableWidth: available, panelWidth: panels.total) == remaining)
            #expect(mode.detailUnobscuredWidth(availableWidth: available, panelWidth: panels.total) == remaining)
        }
    }

    @Test("The transcript of an existing task is not laid out again beside a panel", arguments: panels)
    func existingTaskPreservesProposal(panels: WorkspaceSidePanelWidths) {
        let mode = WorkspaceSidePanelLayoutMode.resolve(sidePanels: panels, detailPresentation: .existingTask)
        for available in windows {
            #expect(mode.detailProposalWidth(availableWidth: available, panelWidth: panels.total) == available)
            #expect(mode.detailUnobscuredWidth(availableWidth: available, panelWidth: panels.total)
                == max(0, available - panels.total))
        }
    }

    @Test("Without a panel every page has the whole width", arguments: otherSurfaces + [.existingTask])
    func noPanel(surface: ContentDetailPresentation) {
        let mode = WorkspaceSidePanelLayoutMode.resolve(sidePanels: .init(), detailPresentation: surface)
        for available in windows {
            #expect(mode.detailProposalWidth(availableWidth: available, panelWidth: 0) == available)
            #expect(mode.detailUnobscuredWidth(availableWidth: available, panelWidth: 0) == available)
        }
    }
}
