import Foundation

enum SearchPanelOverlayResults {
    static func fields(query: String?, taskCount: Int, workspaceCount: Int) -> [String: String] {
        var fields = [
            "task_count": PerformanceTelemetryFields.count(taskCount),
            "workspace_count": PerformanceTelemetryFields.count(workspaceCount)
        ]
        if let query {
            fields["query_length"] = PerformanceTelemetryFields.count(query.count)
        }
        return fields
    }
}
