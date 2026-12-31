import SwiftUI
import ASTRAModels

/// The question before a workspace is archived or deleted. It names what
/// stops, what goes and what stays.
struct WorkspaceArchiveSheet: View {
    let question: WorkspaceArchiveQuestion
    let cancel: () -> Void
    let confirm: () -> Void
    let saveAndConfirm: () -> Void

    static let archiveWidth: CGFloat = 480
    static let deleteWidth: CGFloat = 600

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading
            switch question.kind {
            case .archive(let lines):
                WorkspaceArchiveBox(title: WorkspaceArchiveWords.whileArchived, lines: lines)
                    .fixedSize(horizontal: false, vertical: true)
            case .deleteForever(let deletes, let stays):
                HStack(alignment: .top, spacing: 14) {
                    WorkspaceArchiveBox(title: WorkspaceArchiveWords.deletes, lines: deletes, mark: .goes)
                    WorkspaceArchiveBox(title: WorkspaceArchiveWords.stays, lines: stays, mark: .stays)
                }
                .fixedSize(horizontal: false, vertical: true)
                if !question.unsavedWork.isEmpty { unsavedNote }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                buttons
            }
        }
        .padding(24)
        .frame(width: width)
        .background(Stanford.panelBackground)
        .accessibilityElement(children: .contain)
    }

    private var width: CGFloat {
        if case .archive = question.kind { Self.archiveWidth } else { Self.deleteWidth }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            // The sheet is still here for a moment after the deletion.
            if question.workspace.isLive { WorkspaceTile(workspace: question.workspace, size: 36) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Stanford.heading(20))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Text(detail)
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var title: String {
        switch question.kind {
        case .archive: WorkspaceArchiveWords.archiveQuestion(question.name)
        case .deleteForever: WorkspaceArchiveWords.deleteQuestion(question.name)
        }
    }

    private var detail: String {
        switch question.kind {
        case .archive: WorkspaceArchiveWords.archiveDetail
        case .deleteForever: WorkspaceArchiveWords.deleteDetail
        }
    }

    /// The file stays on the Mac, without the text that only ASTRA has.
    private var unsavedNote: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Stanford.statusWarn)
                .accessibilityHidden(true)
            Text(question.unsavedWork.removalNote)
                .font(Stanford.ui(14))
                .foregroundStyle(Stanford.black)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        CapabilityQuietButton("Cancel", style: .bordered, action: cancel)
            .keyboardShortcut(.cancelAction)
        switch question.kind {
        case .archive:
            CapabilityPrimaryButton(WorkspaceArchiveWords.archive, action: confirm)
                .keyboardShortcut(.defaultAction)
        case .deleteForever:
            // No key for either: Return must not delete a workspace.
            if !question.unsavedWork.isEmpty {
                CapabilityQuietButton(WorkspaceArchiveWords.saveAndDelete, style: .destructive, action: saveAndConfirm)
            }
            WorkspaceDeleteForeverButton(action: confirm)
        }
    }
}

/// The one filled red button of the app: what it does cannot be undone.
private struct WorkspaceDeleteForeverButton: View {
    let action: () -> Void

    /// White words need a dark red in both modes.
    private static let fill = Color(light: 0xB1040E, dark: 0xC5372F)

    var body: some View {
        Button(role: .destructive, action: action) {
            Text(WorkspaceArchiveWords.deleteForever)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Self.fill, in: RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// One list of the question, in the box it shares with its title.
private struct WorkspaceArchiveBox: View {
    enum Mark {
        case goes, stays

        var symbolName: String { self == .goes ? "minus.circle" : "checkmark.circle" }
        var color: Color { self == .goes ? Stanford.statusError : Stanford.paloAltoGreen }
    }

    let title: String
    let lines: [String]
    var mark: Mark?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(Stanford.ui(13, weight: .semibold))
                .foregroundStyle(Stanford.textSecondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let mark {
                        Image(systemName: mark.symbolName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(mark.color)
                            .accessibilityHidden(true)
                    }
                    Text(line)
                        .font(Stanford.ui(14))
                        .foregroundStyle(Stanford.black)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Stanford.cardBackground,
            in: RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Stanford.radiusLarge, style: .continuous)
                .strokeBorder(Stanford.borderRest)
        }
    }
}

/// The questions and the bad news of `WorkspaceArchiveModel`, for one window.
struct WorkspaceArchivePresentation: ViewModifier {
    @Bindable var model: WorkspaceArchiveModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.question) { question in
                WorkspaceArchiveSheet(
                    question: question,
                    cancel: { model.question = nil },
                    confirm: model.confirm,
                    saveAndConfirm: model.saveAndConfirm
                )
                // Over the sheet, which stays open: an alert of the window
                // would wait behind it.
                .workspaceArchiveFailureAlert(failure(isInSheet: true))
            }
            .workspaceArchiveFailureAlert(failure(isInSheet: false))
    }

    private func failure(isInSheet: Bool) -> Binding<WorkspaceArchiveModel.Failure?> {
        Binding(
            get: { (model.question != nil) == isInSheet ? model.failure : nil },
            set: { model.failure = $0 }
        )
    }
}
