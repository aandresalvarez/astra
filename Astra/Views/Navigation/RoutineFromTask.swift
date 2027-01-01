import SwiftUI

private struct RepeatOpenTaskKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    /// Shows a new routine that starts from the open task. The window builds it
    /// again with each of its updates, so only small views read it.
    var repeatOpenTask: () -> Void {
        get { self[RepeatOpenTaskKey.self] }
        set { self[RepeatOpenTaskKey.self] = newValue }
    }
}

/// What the menu of a task and "/routine" open: the page of a new routine. The
/// task page asks with a flag, so that it does not read the environment itself.
struct TaskRoutineRequest: ViewModifier {
    @Binding var isRequested: Bool
    @Environment(\.repeatOpenTask) private var repeatOpenTask

    func body(content: Content) -> some View {
        content.onChange(of: isRequested) {
            guard isRequested else { return }
            isRequested = false
            repeatOpenTask()
        }
    }
}
