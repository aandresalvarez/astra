import SwiftData
import SwiftUI
import ASTRAModels

/// Counts up when a routine of the workspace comes or goes.
///
/// A view that reads `Workspace.schedules` is told about both since macOS 26.
/// Before that it does not hear of the first routine of a workspace, nor that
/// the last one is gone, while the save is always announced.
struct WorkspaceRoutinesWatch: View {
    let workspace: Workspace
    @Binding var changes: Int

    @Environment(\.modelContext) private var modelContext
    @State private var seen = Seen()

    /// What the last look found. No view reads it.
    @MainActor
    private final class Seen {
        var routines: Set<PersistentIdentifier> = []
        var saves: SidebarTaskChangeObservation?

        func look(in workspace: Workspace, changes: Binding<Int>) {
            let routines = Self.routines(of: workspace)
            guard routines != self.routines else { return }
            self.routines = routines
            changes.wrappedValue += 1
        }

        static func routines(of workspace: Workspace) -> Set<PersistentIdentifier> {
            guard workspace.isLive else { return [] }
            return Set(workspace.schedules.filter(\.isLive).map(\.persistentModelID))
        }
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .background { SonomaSaveSignal<TaskSchedule> { seen.look(in: workspace, changes: $changes) } }
            .onAppear { follow() }
            .onDisappear { seen.saves = nil }
            .onChange(of: workspace.persistentModelID) { follow() }
    }

    private func follow() {
        seen.routines = Seen.routines(of: workspace)
        seen.saves = SidebarTaskChangeObservation(context: modelContext, entity: "TaskSchedule") {
            [weak seen, workspace, $changes] _, _, _ in
            // The row leaves the relationship when the save is over.
            Task { seen?.look(in: workspace, changes: $changes) }
        }
    }
}
