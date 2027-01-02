import AppKit
import SwiftUI

/// Copies a text and says so: the icon turns into a check mark for a moment,
/// because a copy that shows nothing gets clicked twice.
struct ChatCopyButton: View {
    let text: String
    /// Replaces `text` when given, and is built when the button is pressed:
    /// for a text too large to hold ready on every pass of the view.
    var textWhenPressed: (() -> String)?
    /// Shown beside the icon when given ("Copy"); the icon alone otherwise.
    var title: String?
    var help = "Copy"
    var fontSize: CGFloat = 12
    var tint = Stanford.textTertiary
    /// A second thing to copy, in the button's menu: the whole turn where
    /// the button copies its answer. Its text is built when it is chosen.
    var alternate: (title: String, text: () -> String)?
    /// When given, the button stays out of sight until this is true (the
    /// pointer is over its message) or the keyboard is on the button.
    var showsWhile: Bool?

    @State private var copied = false
    @FocusState private var hasKeyboardFocus: Bool
    @State private var resetTask: Task<Void, Never>?

    static let confirmationSeconds: Double = 1.6

    /// A button reached with Tab is seen, wherever the pointer is.
    static func isShown(showsWhile: Bool?, hasKeyboardFocus: Bool) -> Bool {
        showsWhile ?? true || hasKeyboardFocus
    }

    var body: some View {
        let isShown = Self.isShown(showsWhile: showsWhile, hasKeyboardFocus: hasKeyboardFocus)
        Button(action: copy) {
            HStack(spacing: 3) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(Stanford.ui(fontSize))
                if let title {
                    Text(copied ? "Copied" : title)
                        .font(Stanford.ui(fontSize))
                }
            }
            .foregroundStyle(copied ? Stanford.interactive : tint)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($hasKeyboardFocus)
        .opacity(isShown ? 1 : 0)
        .allowsHitTesting(isShown)
        .help(copied ? "Copied" : help)
        .accessibilityLabel(copied ? "Copied" : help)
        .appContextMenu(isOn: alternate != nil) {
            if let alternate {
                Button(help) { copy() }
                Button(alternate.title) { Self.write(alternate.text()) }
            }
        }
        .onDisappear { resetTask?.cancel() }
    }

    private func copy() {
        let text = textWhenPressed?() ?? text
        // Nothing was copied, so nothing is confirmed.
        guard !text.isEmpty else { return }
        Self.write(text)
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.confirmationSeconds))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    /// Nothing to copy leaves the pasteboard as it is: a turn still waiting
    /// for its first message must not cost the reader what they had copied.
    static func write(_ text: String, to pasteboard: NSPasteboard = .general) {
        guard !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
