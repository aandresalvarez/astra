import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// A result that nobody has opened yet. Blue everywhere: red already means that
/// a run failed.
struct NewResultDot: View {
    var size: CGFloat = 8
    var tint: Color = Stanford.workspaceTileBlue

    var body: some View {
        Circle()
            .fill(tint)
            .frame(width: size, height: size)
            .help("New result")
            .accessibilityLabel("New result")
    }
}

/// Says that a task is pinned, and pins or unpins it while the pointer is on
/// its row. The menu of the row has the same action for the keyboard.
struct TaskPinButton: View {
    let isPinned: Bool
    let isRowHovered: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: isPinned ? "pin.fill" : "pin")
                .font(Stanford.ui(11, weight: .medium))
                .foregroundStyle(isRowHovered ? Stanford.black : Stanford.textSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isPinned || isRowHovered ? 1 : 0)
        .help(isPinned ? "Unpin" : "Pin")
        .accessibilityLabel(isPinned ? "Unpin" : "Pin")
    }
}

@MainActor
enum TaskPinning {
    /// `updatedAt` stays: a pin is not work, and must not make a task recent.
    static func set(_ isPinned: Bool, for task: AgentTask, in context: ModelContext) {
        guard task.isPinned != isPinned else { return }
        task.isPinned = isPinned
        WorkspacePersistenceCoordinator.saveAndAutoExport(workspace: task.workspace, modelContext: context)
    }

    static func toggle(_ task: AgentTask, in context: ModelContext) {
        set(!task.isPinned, for: task, in: context)
    }
}
