import SwiftUI

/// What the first line of the box says about a page: the agent sees only the
/// page that the person gave it, and here they give it.
enum TaskPageChipState: Equatable, Sendable {
    /// The page that is on screen, which the task does not have.
    case offer
    /// The page that the task has, or that the next new task gets.
    case given(TaskPageState)

    /// The page that the task has comes first: it has no more than one.
    static func resolve(given: TaskPageState?, canOffer: @autoclosure () -> Bool) -> Self? {
        if let given { return .given(given) }
        return canOffer() ? .offer : nil
    }

    var isGiven: Bool { self != .offer }

    /// Only while nothing happens on the page. In a run the strip under its
    /// address has the button that stops it.
    var canRemove: Bool { self == .given(.idle) }

    var note: String? {
        guard case .given(let state) = self else { return nil }
        return TaskPageWords.note(state)
    }

    var help: String { isGiven ? TaskPageWords.showHelp : TaskPageWords.offerHelp }

    /// The words of the chip without the note, which has a color of its own.
    func title(page title: String, address: String) -> String {
        isGiven
            ? BrowserPageName.text(title: title, address: address)
            : TaskPageWords.offer(BrowserPageName.inSentence(title: title, address: address))
    }

    /// What VoiceOver says for the ✕.
    static func removeLabel(page title: String, address: String) -> String {
        "Remove \(BrowserPageName.inSentence(title: title, address: address))"
    }
}

/// A page in the first line of the box. It follows the name of the page, so the
/// composer around it does not have to.
struct TaskPageChip: View {
    @ObservedObject var page: ShelfBrowserSession
    let state: TaskPageChipState
    /// Gives the page that is offered, and shows the one that is given.
    let onOpen: () -> Void
    let onRemove: () -> Void

    static let height: CGFloat = 26
    static let maxWidth: CGFloat = 420

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onOpen) { label }
                .buttonStyle(.plain)
                .help(state.help)
                .accessibilityLabel([title, state.note].compactMap { $0 }.joined(separator: ", "))
                .accessibilityHint(state.help)
            if state.canRemove { removeButton }
        }
        .background { Capsule().fill(state.isGiven ? tint.opacity(0.10) : .clear) }
        .overlay {
            Capsule().strokeBorder(
                state.isGiven ? tint.opacity(Stanford.strokeFocus) : Color.primary.opacity(Stanford.strokeActive),
                style: StrokeStyle(lineWidth: 1, dash: state.isGiven ? [] : [3, 3])
            )
        }
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String { state.title(page: page.pageTitle, address: page.currentURL) }

    private var tint: Color {
        guard case .given(let state) = state else { return Stanford.workspaceAccent }
        return TaskPageMark.color(state, isOwn: true)
    }

    private var label: some View {
        HStack(spacing: 6) {
            if case .given(let state) = state {
                TaskPageMark(state: state)
            } else {
                Image(systemName: "plus")
                    .font(Stanford.ui(10, weight: .bold))
                    .foregroundStyle(Stanford.textSecondary)
                    .accessibilityHidden(true)
            }
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
            if let note = state.note {
                Text(note)
                    .foregroundStyle(state == .given(.signIn) ? Stanford.black : Stanford.textSecondary)
                    .fixedSize()
            }
        }
        .font(Stanford.ui(12, weight: .medium))
        .foregroundStyle(state.isGiven ? Stanford.black : Stanford.textSecondary)
        .padding(.leading, 9)
        .padding(.trailing, state.canRemove ? 4 : 10)
        .frame(height: Self.height)
        .contentShape(Rectangle())
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark")
                .font(Stanford.ui(9, weight: .bold))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 22, height: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(TaskPageWords.makePrivate)
        .accessibilityLabel(TaskPageChipState.removeLabel(page: page.pageTitle, address: page.currentURL))
    }
}
