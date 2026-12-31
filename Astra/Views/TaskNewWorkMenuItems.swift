import SwiftUI

/// The part of a task's "…" menu that leads to a next message, a fork or a
/// routine. None of them has a place in an archived workspace.
struct TaskNewWorkMenuItems: View {
    let hasRuns: Bool
    @Binding var showsContextPreview: Bool
    @Binding var showsCheckpoints: Bool
    @Binding var showsRoutineEditor: Bool
    @Environment(\.isWorkspaceArchived) private var isArchived
    @Environment(\.usesWorkspaceShell) private var usesWorkspaceShell

    var body: some View {
        if !isArchived {
            Button("Context Preview", systemImage: "doc.text.magnifyingglass") { showsContextPreview = true }
            Button("Checkpoints", systemImage: "clock.arrow.circlepath") { showsCheckpoints = true }
                .disabled(!hasRuns)
            if usesWorkspaceShell {
                Button("Repeat this task…", systemImage: "repeat") { showsRoutineEditor = true }
            } else {
                Button("Convert to Routine", systemImage: "arrow.triangle.2.circlepath") { showsRoutineEditor = true }
            }
        }
    }
}
