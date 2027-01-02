import SwiftUI

/// The sign of a page that a task has: on its tab, under its address and in the
/// composer.
struct TaskPageMark: View {
    let state: TaskPageState
    /// The task that is open has the page.
    var isOwn = true
    var size: CGFloat = 12

    static let symbolName = "cursorarrow"

    var body: some View {
        Image(systemName: Self.symbolName)
            .font(Stanford.ui(size, weight: .semibold))
            .foregroundStyle(Self.color(state, isOwn: isOwn))
            .symbolEffect(.pulse, isActive: isOwn && state == .working)
            .accessibilityHidden(true)
    }

    static func color(_ state: TaskPageState, isOwn: Bool) -> Color {
        guard isOwn else { return Stanford.textSecondary }
        return state == .signIn ? Stanford.poppy : Stanford.workspaceAccent
    }
}
