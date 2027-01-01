import Foundation
import SwiftData
import ASTRAModels

/// Keeps transition measurement attribution at the ContentView boundary where
/// the final destination and incoming task identity are known.
extension ContentView {
    func beginScreenTransitionIfNeeded(
        to item: WorkspaceCanvasItem?,
        source: String,
        baseDestination: String? = nil,
        taskID: UUID? = nil,
        usesSelectedTask: Bool = true
    ) {
        let panels = ScreenTransitionPanelChange.beforeCanvasChange(
            current: activeWorkspaceCanvasItem, detailsShown: showsTaskDetails, next: item,
            hasWorkspace: effectiveWorkspace != nil
        )
        guard activeWorkspaceCanvasItem != item || panels.previous != panels.next else { return }
        beginScreenTransition(
            destination: screenTransitionDestination(item, baseDestination: baseDestination),
            source: source,
            taskID: taskID,
            usesSelectedTask: usesSelectedTask,
            panels: panels
        )
    }

    /// The right-side panel on screen now: a shelf, the details, or none.
    var currentRightPanelName: String? {
        rightPanelName(afterCanvasChange: activeWorkspaceCanvasItem)
    }

    private func rightPanelName(afterCanvasChange item: WorkspaceCanvasItem?) -> String? {
        ScreenTransitionPanelChange.panelName(canvas: item, detailsShown: showsTaskDetails,
                                             hasWorkspace: effectiveWorkspace != nil)
    }

    func beginScreenTransition(
        destination: String,
        source: String,
        taskID: UUID? = nil,
        usesSelectedTask: Bool = true,
        panels: ScreenTransitionPanelChange
    ) {
        let affectedTask = usesSelectedTask ? selectedTask : nil
        screenTransitionCoordinator.begin(
            destination: destination,
            source: source,
            taskID: usesSelectedTask ? selectedTask?.id : taskID,
            context: panels.fields.merging(ScreenTransitionTaskFacts.fields(task: affectedTask, in: modelContext)) { _, taskValue in taskValue }
        )
    }

    func screenTransitionDestination(_ item: WorkspaceCanvasItem?, baseDestination: String? = nil) -> String {
        item.map { "shelf_\($0.rawValue)" }
            ?? baseDestination
            ?? (selectedTask != nil ? "task_chat" : openGlobalPage?.screenName ?? "workspace_home")
    }
}
