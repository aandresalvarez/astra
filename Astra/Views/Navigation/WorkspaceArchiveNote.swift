import SwiftUI

/// What just left the list, at the bottom of the bar, with the way back. It
/// reads the model itself: the bar above it does not run again for a note.
struct WorkspaceArchiveNote: View {
    let model: WorkspaceArchiveModel
    var isNarrow = false

    var body: some View {
        if let note = model.note {
            content(note)
                .padding(.horizontal, isNarrow ? 0 : 10)
                .padding(.bottom, 10)
                .id(note.id)
                .transition(.opacity)
                .onAppear { AccessibilityNotification.Announcement(announcement(note)).post() }
        }
    }

    private func announcement(_ note: WorkspaceArchiveModel.Note) -> String {
        note.canUndo ? "\(note.text). You can undo this at the bottom of the workspace bar." : note.text
    }

    @ViewBuilder
    private func content(_ note: WorkspaceArchiveModel.Note) -> some View {
        if isNarrow { icon(note) } else { words(note) }
    }

    private func words(_ note: WorkspaceArchiveModel.Note) -> some View {
        HStack(spacing: 8) {
            Text(note.text)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.readingText)
                .lineLimit(2)
                .help(note.text)
            Spacer(minLength: 4)
            if note.canUndo {
                Button(WorkspaceArchiveWords.undo, action: model.undo)
                    .buttonStyle(.plain)
                    .font(Stanford.ui(13, weight: .semibold))
                    .foregroundStyle(Stanford.interactive)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            Color.primary.opacity(Stanford.fillTint),
            in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
        )
        .accessibilityElement(children: .contain)
    }

    /// The narrow bar has room for an icon. The words are its tooltip.
    @ViewBuilder
    private func icon(_ note: WorkspaceArchiveModel.Note) -> some View {
        Group {
            if note.canUndo {
                WorkspaceBarIconButton(
                    symbolName: WorkspaceArchiveWords.restoreSymbol,
                    title: "\(note.text). \(WorkspaceArchiveWords.undo)", action: model.undo
                )
            } else {
                WorkspaceBarIcon(symbolName: "checkmark")
                    .help(note.text)
                    .accessibilityLabel(note.text)
            }
        }
        .frame(height: WorkspaceBarLayout.narrowIconRowHeight)
        .frame(maxWidth: .infinity)
    }
}
