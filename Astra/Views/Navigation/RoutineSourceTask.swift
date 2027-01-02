import SwiftData
import SwiftUI
import ASTRAModels

/// The task that a routine was made from.
@MainActor
enum RoutineSourceTask {
    /// For an action or once for a page, and never in a body.
    static func find(_ id: UUID?, in workspace: Workspace, modelContext: ModelContext) -> AgentTask? {
        guard let id, workspace.isLive else { return nil }
        let copies = try? modelContext.fetch(FetchDescriptor<AgentTask>(predicate: #Predicate { $0.id == id }))
        // Imported copies have the same `id`.
        return copies?.first { $0.isLive && $0.workspace === workspace }
    }
}

/// Under the request: a routine that was made from a task knows its
/// conversation.
struct RoutineConversationLine: View {
    let sourceTaskID: UUID?
    let workspace: Workspace
    let open: (AgentTask) -> Void
    @State private var task: AgentTask?
    @State private var hasLooked = false
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let task, task.isLive {
                Text(RoutinePageText.knowsConversation).fixedSize()
                Button { open(task) } label: {
                    Text("“\(task.title)”.").foregroundStyle(Stanford.workspaceAccent).lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Open the task")
            } else {
                Text(RoutinePageText.knowsLostConversation).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(Stanford.ui(13))
        .foregroundStyle(Stanford.textSecondary)
        .opacity(hasLooked ? 1 : 0)
        .onChange(of: sourceTaskID, initial: true) {
            task = RoutineSourceTask.find(sourceTaskID, in: workspace, modelContext: modelContext)
            hasLooked = true
        }
    }
}
