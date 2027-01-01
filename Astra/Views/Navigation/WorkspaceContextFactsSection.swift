import SwiftUI

/// The remembered facts, at the end of the Context page. A fact is read as a
/// line and edited in that line.
struct WorkspaceContextFactsSection: View {
    let facts: [String]
    let draft: WorkspaceContextDraft
    let saver: WorkspaceContextSaver
    /// In an archived workspace a fact can be read and copied.
    var isReadOnly = false
    @State private var pendingRemoval: PendingRemoval?

    private struct PendingRemoval {
        let index: Int
        let fact: String

        var message: String {
            let detail = fact.trimmingCharacters(in: .whitespacesAndNewlines)
            let shown = detail.isEmpty ? "This fact" : "\u{201c}\(detail.prefix(80))\u{201d}"
            return "\(shown) will be removed from this workspace's remembered facts."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            WorkspacePageHeader(
                title: "Remembered facts",
                detail: isReadOnly ? "" : "Short details to keep in mind. In a task, you can also type /remember."
            ) {
                if !isReadOnly, !isWritingNewFact {
                    WorkspacePageVerb("Add") { draft.openFact(.new) }
                        .help("Add a fact")
                        .disabled(draft.fact?.isChanged == true)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                    if index > 0 { SubtleDivider() }
                    if isReadOnly {
                        Text(fact)
                            .font(Stanford.ui(15))
                            .foregroundStyle(Stanford.black)
                            .textSelection(.enabled)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: WorkspacePageLayout.rowHeight, alignment: .leading)
                    } else if openIndex == index {
                        field(removing: PendingRemoval(index: index, fact: fact))
                    } else {
                        row(fact, at: index)
                    }
                }
                if isWritingNewFact {
                    if !facts.isEmpty { SubtleDivider() }
                    field(removing: nil)
                }
            }
        }
        .confirmationDialog(
            "Remove this fact?",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { isPresented in if !isPresented { pendingRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { removal in
            Button("Remove", role: .destructive) {
                saver.removeFact(removal.fact, at: removal.index, closing: draft)
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { removal in
            Text(removal.message)
        }
    }

    /// The open fact's line. The list can change under it, so a fact that is
    /// no longer in its place is written as a new one, at the end.
    private var openIndex: Int? {
        guard let fact = draft.fact, let index = fact.index, facts.indices.contains(index),
              facts[index] == fact.original else { return nil }
        return index
    }

    private var isWritingNewFact: Bool { draft.fact != nil && openIndex == nil }

    private func row(_ fact: String, at index: Int) -> some View {
        Button {
            draft.openFact(WorkspaceContextFactEdit(opening: fact, at: index))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(fact)
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.black)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Text("Edit")
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.interactive)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: WorkspacePageLayout.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(draft.fact?.isChanged == true)
        .help("Edit this fact")
        .accessibilityHint("Edits this fact")
    }

    private func field(removing removal: PendingRemoval?) -> some View {
        WorkspaceContextFactField(
            draft: draft,
            save: { saver.saveFact(of: draft) },
            remove: removal.map { removal in { pendingRemoval = removal } }
        )
        .id(draft.fact?.index)
    }
}

private struct WorkspaceContextFactField: View {
    let draft: WorkspaceContextDraft
    let save: () -> Void
    let remove: (() -> Void)?
    @FocusState private var isFocused: Bool
    @Environment(\.isCoveredByShelf) private var isCovered

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(
                "Fact",
                text: Binding(get: { draft.fact?.text ?? "" }, set: { draft.editFact($0) }),
                prompt: Text("For example: reports are written in Markdown."),
                axis: .vertical
            )
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(Stanford.ui(15))
            .lineLimit(1...6)
            .focused($isFocused)
            .disabled(isCovered)
            .onSubmit(save)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .overlay {
                RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
                    .strokeBorder(
                        isFocused ? Stanford.focusRing.opacity(Stanford.strokeFocus) : Stanford.borderRest,
                        lineWidth: Stanford.strokeFocusWidth
                    )
            }
            // The text, not the frame, lines up with the facts around it.
            .padding(.horizontal, -10)
            HStack(spacing: 8) {
                if let remove {
                    WorkspacePageVerb("Remove", action: remove)
                        .help("Remove this fact")
                }
                Spacer(minLength: 0)
                Button("Cancel") { draft.closeFact() }
                    .buttonStyle(WorkspaceContextButtonStyle(isPrimary: false))
                Button("Save", action: save)
                    .buttonStyle(WorkspaceContextButtonStyle(isPrimary: true))
                    .disabled(draft.fact?.canSave != true)
                    // ⌘S belongs to the instructions while they have changes.
                    .keyboardShortcut(draft.hasChangedInstructions ? nil : KeyboardShortcut("s"))
            }
        }
        .padding(.vertical, 12)
        // Escape closes a fact that has nothing to lose, and never discards.
        .onExitCommand { if draft.fact?.isChanged != true { draft.closeFact() } }
        .task { isFocused = true }
    }
}
