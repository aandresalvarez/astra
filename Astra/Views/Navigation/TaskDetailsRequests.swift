import SwiftUI
import ASTRAModels

private struct ShowTaskDetailsKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    /// Opens the details beside the open task. The window builds it again with
    /// each of its updates, so only small views read it.
    var showTaskDetails: () -> Void {
        get { self[ShowTaskDetailsKey.self] }
        set { self[ShowTaskDetailsKey.self] = newValue }
    }
}

/// What the task page and its details ask of each other. The page shows the
/// details from an answer that changed files. The details show the preview of
/// the next message, which only the page can make: it has the text of the
/// composer.
struct TaskDetailsRequests: ViewModifier {
    let task: AgentTask
    @Binding var wantsDetails: Bool
    @Binding var showsContextPreview: Bool
    @Environment(\.showTaskDetails) private var showTaskDetails
    @Environment(TaskDetailsModel.self) private var model: TaskDetailsModel?

    func body(content: Content) -> some View {
        content
            .onChange(of: wantsDetails) {
                guard wantsDetails else { return }
                wantsDetails = false
                showTaskDetails()
            }
            .onChange(of: model?.contextPreviewTask) {
                if model?.takeContextPreviewRequest(of: task) == true { showsContextPreview = true }
            }
    }
}
