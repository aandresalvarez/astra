import SwiftUI

/// Under the address of a page that a task has: what the task does here, and the
/// one thing that the person can do about it.
struct TaskPageStrip: View {
    let words: TaskPageWords.Strip
    let state: TaskPageState
    /// The task that is open has the page.
    let isOwn: Bool
    let action: () -> Void

    static let height: CGFloat = 48

    var body: some View {
        HStack(spacing: 10) {
            TaskPageMark(state: state, isOwn: isOwn, size: 14).frame(width: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(words.title)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                Text(words.detail)
                    .font(Stanford.ui(12))
                    .foregroundStyle(Stanford.textSecondary)
            }
            .lineLimit(1)
            // The name of another task can be longer than the shelf is wide.
            .help(words.title)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 6)
            CapabilityQuietButton(words.button, style: .bordered, action: action)
                .help(words.help)
                .accessibilityHint(words.help)
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: Self.height)
        .background(tint)
        .accessibilityElement(children: .contain)
    }

    private var tint: Color {
        guard isOwn else { return Color.primary.opacity(Stanford.fillSoft) }
        return TaskPageMark.color(state, isOwn: true).opacity(Stanford.fillTint)
    }
}
