import Testing
import CoreGraphics
import Foundation
@testable import ASTRA

/// The layout math of the window: room for the names of the workspace bar, and
/// the width of a conversation beside a panel. `WorkspaceSidePanelWidthsTests`
/// has how the panels share their room.
@Suite("PanelLayoutGeometry")
struct PanelLayoutGeometryTests {

    @Test("Wide transcript uses the available width across shelf toggles")
    func wideTranscriptUsesAvailableSpaceAcrossShelfToggle() {
        let shelfClosedViewport: CGFloat = 1_350
        let shelfOpenViewport: CGFloat = 650

        #expect(abs(TaskChatLayoutGeometry.columnMaxWidth(for: shelfClosedViewport) - 1_003.08) < 0.01)
        #expect(TaskChatLayoutGeometry.columnMaxWidth(for: shelfOpenViewport) == 618)
        #expect(TaskChatLayoutGeometry.columnMaxWidth(for: shelfClosedViewport) > 900)
    }

    @Test("Compact transcript still consumes only its available width")
    func compactTranscriptWidthRemainsResponsive() {
        #expect(TaskChatLayoutGeometry.horizontalPadding(for: 500) == 12)
        #expect(TaskChatLayoutGeometry.columnMaxWidth(for: 500) == 476)
        #expect(TaskChatLayoutGeometry.horizontalPadding(for: 700) == 16)
        #expect(TaskChatLayoutGeometry.columnMaxWidth(for: 700) == 668)
    }

    @Test("Chat viewport uses only the detail width not obscured by the Files shelf")
    func chatViewportFitsBesideCanvasShelf() {
        #expect(
            TaskChatLayoutGeometry.visibleViewportWidth(
                proposedWidth: 1_350,
                unobscuredWidth: 650
            ) == 650
        )
        #expect(
            TaskChatLayoutGeometry.visibleViewportWidth(
                proposedWidth: 1_350,
                unobscuredWidth: 1_700
            ) == 1_350
        )
    }

    @Test("Main window opens wide enough for a bar with names and a right panel")
    func mainWindowDefaultSizeSupportsSidePanels() {
        #expect(AppWindowLayout.mainMinimumWidth == 900)
        #expect(AppWindowLayout.mainMinimumHeight == 600)
        #expect(AppWindowLayout.mainDefaultWidth == 1_360)
        #expect(AppWindowLayout.mainDefaultHeight == 750)
        #expect(WorkspaceShellLayout.fitsBarNames(
            windowWidth: AppWindowLayout.mainDefaultWidth, hasRightSidePanel: true
        ))
    }

    @Test("The bar has room for names at exactly these widths, and before the window is measured")
    func roomForBarNames() {
        #expect(WorkspaceShellLayout.fitsBarNames(windowWidth: 1_210, hasRightSidePanel: true))
        #expect(!WorkspaceShellLayout.fitsBarNames(windowWidth: 1_209, hasRightSidePanel: true))
        #expect(WorkspaceShellLayout.fitsBarNames(windowWidth: 720, hasRightSidePanel: false))
        #expect(!WorkspaceShellLayout.fitsBarNames(windowWidth: 719, hasRightSidePanel: false))
        #expect(WorkspaceShellLayout.fitsBarNames(windowWidth: 0, hasRightSidePanel: true))
    }

    @Test("Workspace shelf visibility uses stable persisted item values")
    func workspaceShelfVisibilityUsesStablePersistedValues() {
        #expect(WorkspaceCanvasItem.plan.rawValue == "plan")
        #expect(WorkspaceCanvasItem.markdown.rawValue == "markdown")
        #expect(WorkspaceCanvasItem.browser.rawValue == "browser")
        #expect(WorkspaceCanvasItem.query.rawValue == "query")
        #expect(WorkspaceCanvasItem.appPreview.rawValue == "appPreview")
        #expect(WorkspaceCanvasItem.markdown.shelfID == .files)
        #expect(ShelfID.files.workspaceCanvasItem.rawValue == "markdown")
    }

    @Test("Target plan presentation seeds cache from the validated target task")
    func targetPlanPresentationSeedsCacheFromValidatedTargetTask() {
        let previousTaskID = UUID()
        let targetTaskID = UUID()

        #expect(WorkspacePlanCanvasPresentationTransition.cachedHasPlanContentAfterTargetValidation(
            previousTaskID: previousTaskID,
            targetTaskID: targetTaskID,
            currentCachedHasPlanContent: false,
            targetHasPlanContent: true
        ))
        #expect(!WorkspacePlanCanvasPresentationTransition.cachedHasPlanContentAfterTargetValidation(
            previousTaskID: previousTaskID,
            targetTaskID: targetTaskID,
            currentCachedHasPlanContent: true,
            targetHasPlanContent: false
        ))
        #expect(!WorkspacePlanCanvasPresentationTransition.cachedHasPlanContentAfterTargetValidation(
            previousTaskID: targetTaskID,
            targetTaskID: targetTaskID,
            currentCachedHasPlanContent: false,
            targetHasPlanContent: true
        ))
    }
}
