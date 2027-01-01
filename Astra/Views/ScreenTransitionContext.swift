import Foundation
import SwiftData
import ASTRAModels

/// Explicit before/after facts prevent omitted destinations from looking like
/// closes, and let restoration record its start before mutating presentation.
struct ScreenTransitionPanelChange: Equatable {
    let previous: String?
    let next: String?

    var fields: [String: String] {
        ["direction": ScreenTransitionDirection.resolve(previousPanel: previous, nextPanel: next),
         "panel_before": previous ?? "none", "panel_after": next ?? "none"]
    }

    static func beforeCanvasChange(
        current: WorkspaceCanvasItem?, detailsShown: Bool, next: WorkspaceCanvasItem?, hasWorkspace: Bool
    ) -> Self {
        .init(previous: panelName(canvas: current, detailsShown: detailsShown, hasWorkspace: hasWorkspace),
              next: panelName(canvas: next, detailsShown: detailsShown, hasWorkspace: hasWorkspace))
    }

    static func panelName(canvas: WorkspaceCanvasItem?, detailsShown: Bool, hasWorkspace: Bool) -> String? {
        if let canvas { return "shelf_\(canvas.rawValue)" }
        return detailsShown && hasWorkspace ? "task_details" : nil
    }
}

enum ScreenTransitionTaskFacts {
    @MainActor
    static func fields(task: AgentTask?, in context: ModelContext) -> [String: String] {
        guard let task else { return [:] }
        var fields = ["input_count": PerformanceTelemetryFields.count(task.inputs.count)]
        let ownerID = task.persistentModelID
        let runs = FetchDescriptor<TaskRun>(predicate: #Predicate { $0.task?.persistentModelID == ownerID })
        if let count = try? context.fetchCount(runs) {
            fields["run_count"] = PerformanceTelemetryFields.count(count)
        }
        return fields
    }
}
