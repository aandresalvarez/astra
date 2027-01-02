import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// What the Context page writes to a workspace. Every change goes through the
/// same save and export as in the other places that edit the workspace.
@MainActor
struct WorkspaceContextSaver {
    static let notSaved = "ASTRA could not save the change. Try again."

    let workspace: Workspace
    /// Throws when the change is not in the store.
    let commit: (Workspace) throws -> Void

    init(workspace: Workspace, commit: @escaping (Workspace) throws -> Void) {
        self.workspace = workspace
        self.commit = commit
    }

    init(workspace: Workspace, modelContext: ModelContext) {
        self.init(workspace: workspace) {
            try WorkspacePersistenceCoordinator.saveAndAutoExportOrThrow(workspace: $0, modelContext: modelContext)
        }
    }

    /// False when nothing was stored: there is no change, the saved text
    /// changed somewhere else and someone has to choose, the workspace was
    /// deleted while the page was still open, or the save failed.
    @discardableResult
    func saveInstructions(of draft: WorkspaceContextDraft) -> Bool {
        guard workspace.isLive, let text = draft.textToSave(over: workspace.instructions),
              store(text, in: \.instructions, as: .instructions, from: draft) else { return false }
        draft.didSave(text)
        return true
    }

    func saveFact(of draft: WorkspaceContextDraft) {
        guard workspace.isLive, let fact = draft.fact, fact.canSave else { return }
        if fact.isChanged {
            let facts = WorkspaceContextFacts.saving(fact, in: workspace.memories)
            guard store(facts, in: \.memories, as: .facts, from: draft) else { return }
        }
        draft.closeFact()
    }

    func removeFact(_ fact: String, at index: Int, closing draft: WorkspaceContextDraft) {
        guard workspace.isLive else { return }
        let remaining = WorkspaceContextFacts.removing(fact, at: index, from: workspace.memories)
        if remaining != workspace.memories {
            guard store(remaining, in: \.memories, as: .facts, from: draft) else { return }
        }
        draft.closeFact()
    }

    /// When the save fails, the workspace is as it was and the draft keeps what
    /// the person wrote, so they can try again. The save logs the reason.
    private func store<Value>(
        _ value: Value, in field: ReferenceWritableKeyPath<Workspace, Value>,
        as part: WorkspaceContextDraft.SavedPart, from draft: WorkspaceContextDraft
    ) -> Bool {
        let before = (value: workspace[keyPath: field], updatedAt: workspace.updatedAt)
        workspace[keyPath: field] = value
        workspace.updatedAt = Date()
        do {
            try commit(workspace)
            return true
        } catch {
            workspace[keyPath: field] = before.value
            workspace.updatedAt = before.updatedAt
            draft.saveFailed(part)
            return false
        }
    }
}

/// The context of a workspace: its instructions and its remembered facts, as
/// one page that is read and edited in the same place.
///
/// In an archived workspace it is only read. It then shows the saved text, and
/// a draft with changes waits in `drafts` until the restore.
struct WorkspaceContextPage: View {
    let workspace: Workspace
    let drafts: WorkspaceContextDraftStore
    /// Set by an action that means "write here", such as Edit on Overview.
    var startsWithCursor = false
    /// Runs after each change. Nil is the usual save and export.
    var commit: ((Workspace) -> Void)?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        // The page can run once more after its workspace was deleted, and
        // reading the facts then traps. So everything it shows is read here,
        // after the check, and the views below get values: SwiftUI runs a
        // closure such as `GeometryReader`'s again without the body around it.
        if workspace.isLive {
            WorkspaceContextPageContent(
                instructions: workspace.instructions,
                facts: workspace.memories,
                editor: WorkspaceContextEditor(
                    draft: isArchived
                        ? WorkspaceContextDraft(savedText: workspace.instructions)
                        : drafts.draft(for: workspace),
                    startsWithCursor: startsWithCursor,
                    isReadOnly: isArchived
                ),
                saver: saver,
                isReadOnly: isArchived,
                hasWaitingDraft: isArchived && drafts.hasUnsavedChanges(in: workspace.id)
            )
            // Another workspace is another text, with its own history and cursor.
            .id(PageIdentity(workspaceID: workspace.id, isArchived: isArchived))
        } else {
            Color.clear
        }
    }

    private struct PageIdentity: Hashable {
        let workspaceID: UUID
        let isArchived: Bool
    }

    private var saver: WorkspaceContextSaver {
        if let commit { return WorkspaceContextSaver(workspace: workspace, commit: commit) }
        return WorkspaceContextSaver(workspace: workspace, modelContext: modelContext)
    }
}

enum WorkspaceContextPageLayout {
    static let outlineWidth: CGFloat = 268
    static let outlineMinimumPageWidth: CGFloat = 900
    static let toolbarHeight: CGFloat = 48
    static let emptyTextHeight: CGFloat = 120
    static let textHeight: CGFloat = 24

    /// One heading needs no outline.
    static func showsOutline(pageWidth: CGFloat, headingCount: Int) -> Bool {
        pageWidth >= outlineMinimumPageWidth && headingCount > 1
    }
}

private struct WorkspaceContextPageContent: View {
    /// The saved text. What the page shows is the draft.
    let instructions: String
    let facts: [String]
    let saver: WorkspaceContextSaver
    let isReadOnly: Bool
    /// The person wrote something before the workspace was archived.
    let hasWaitingDraft: Bool
    /// The first one stays for as long as the page does.
    @State private var editor: WorkspaceContextEditor

    private var draft: WorkspaceContextDraft { editor.draft }

    init(
        instructions: String,
        facts: [String],
        editor: WorkspaceContextEditor,
        saver: WorkspaceContextSaver,
        isReadOnly: Bool,
        hasWaitingDraft: Bool
    ) {
        self.instructions = instructions
        self.facts = facts
        self.saver = saver
        self.isReadOnly = isReadOnly
        self.hasWaitingDraft = hasWaitingDraft
        _editor = State(initialValue: editor)
    }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if WorkspaceContextPageLayout.showsOutline(
                    pageWidth: geometry.size.width, headingCount: editor.outline.items.count
                ) {
                    WorkspaceContextOutlineView(
                        outline: editor.outline,
                        factCount: facts.count,
                        go: editor.go(to:)
                    )
                    .frame(width: WorkspaceContextPageLayout.outlineWidth)
                    Rectangle().fill(Stanford.separator).frame(width: 1)
                }
                page
            }
        }
        .background(Stanford.workspaceContent)
        .onAppear { draft.savedTextChanged(to: instructions) }
        .onChange(of: instructions) { _, saved in draft.savedTextChanged(to: saved) }
    }

    private var page: some View {
        VStack(spacing: 0) {
            if !isReadOnly {
                WorkspaceContextToolbar(draft: draft, formatting: editor.formatting, save: save)
                Divider()
            }
            if draft.conflictingText != nil {
                WorkspaceContextConflictLine(draft: draft)
                Divider()
            }
            if draft.failedSaves > 0 {
                WorkspaceContextFailureLine(draft: draft)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    WorkspacePageHeader(
                        title: "Instructions",
                        detail: "How to work here. Every task in this workspace follows them."
                    ) {}
                    .padding(.bottom, 18)
                    if hasWaitingDraft {
                        readingLine(WorkspaceArchiveWords.unsavedContext)
                            .padding(.bottom, 18)
                    }
                    if isReadOnly, draft.isEmpty {
                        readingLine(WorkspaceArchiveWords.noInstructions)
                    } else {
                        editorView
                    }
                    if !isReadOnly || !facts.isEmpty {
                        Divider()
                            .padding(.top, 36)
                            .padding(.bottom, 26)
                        WorkspaceContextFactsSection(
                            facts: facts, draft: draft, saver: saver, isReadOnly: isReadOnly
                        )
                    }
                }
                .frame(maxWidth: WorkspacePageLayout.columnWidth, alignment: .leading)
                .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
                .padding(.vertical, WorkspacePageLayout.verticalPadding)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func readingLine(_ text: String) -> some View {
        Text(text)
            .font(Stanford.ui(14))
            .foregroundStyle(Stanford.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var editorView: some View {
        WorkspaceContextTextEditor(
            editor: editor,
            minimumHeight: draft.isEmpty
                ? WorkspaceContextPageLayout.emptyTextHeight : WorkspaceContextPageLayout.textHeight
        )
        .overlay(alignment: .topLeading) {
            if draft.isEmpty {
                Text("Write how ASTRA should work here. For example: run the tests before you open a pull request.")
                    .font(Stanford.chatBody())
                    .foregroundStyle(Stanford.textTertiary)
                    .allowsHitTesting(false)
            }
        }
    }

    private func save() {
        editor.commitComposition()
        saver.saveInstructions(of: draft)
    }
}

/// The tools, and what happened to the text. Cancel and Save are there only
/// when there is something to save.
private struct WorkspaceContextToolbar: View {
    let draft: WorkspaceContextDraft
    let formatting: WorkspaceInstructionEditorController
    let save: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // The tools and Save keep their width: on a narrow page only the
            // notice between them gets shorter.
            WorkspaceInstructionToolbar(controller: formatting)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
            if let notice = draft.lengthNotice {
                WorkspaceContextLengthLabel(notice: notice)
                    .layoutPriority(1)
            }
            actions
        }
        // The first tool's glyph, not its button, lines up with the text.
        .padding(.leading, -8)
        .frame(maxWidth: WorkspacePageLayout.columnWidth)
        .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
        .frame(maxWidth: .infinity)
        .frame(height: WorkspaceContextPageLayout.toolbarHeight)
    }

    @ViewBuilder
    private var actions: some View {
        if draft.hasChangedInstructions {
            if draft.conflictingText == nil {
                HStack(spacing: 8) {
                    Button("Cancel") { draft.cancel() }
                        .buttonStyle(WorkspaceContextButtonStyle(isPrimary: false))
                        .help("Go back to the saved text")
                    Button("Save", action: save)
                        .buttonStyle(WorkspaceContextButtonStyle(isPrimary: true))
                        .pageShortcut("s")
                        .help("Save (⌘S)")
                }
                .fixedSize()
            }
        } else if case .saved = draft.note {
            WorkspaceContextNote(systemImage: "checkmark", text: "Saved")
                .help("Tasks use it from their next message.")
        } else if case .discarded = draft.note {
            HStack(spacing: 10) {
                WorkspaceContextNote(systemImage: "arrow.uturn.backward", text: "Changes discarded")
                WorkspacePageVerb("Undo") { draft.restoreDiscardedText() }
            }
            .fixedSize()
        }
    }
}

private struct WorkspaceContextNote: View {
    let systemImage: String
    let text: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .font(Stanford.ui(13))
            .foregroundStyle(Stanford.textSecondary)
            .lineLimit(1)
            .fixedSize()
    }
}

private struct WorkspaceContextLengthLabel: View {
    let notice: WorkspaceContextLength.Notice

    var body: some View {
        switch notice {
        case .near(let count):
            label(
                "\(count.formatted()) of \(WorkspaceContextLength.limit.formatted()) characters",
                short: count.formatted(),
                systemImage: "info.circle",
                color: Stanford.textSecondary
            )
        case .over(let extra):
            label(
                "\(extra.formatted()) characters too long. Tasks may miss the end.",
                short: "\(extra.formatted()) too long",
                systemImage: "exclamationmark.triangle",
                color: Stanford.statusWarn
            )
        }
    }

    private func label(_ text: String, short: String, systemImage: String, color: Color) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(text)
            Text(short).help(text).accessibilityLabel(text)
            Image(systemName: systemImage).help(text).accessibilityLabel(text)
        }
        .font(Stanford.ui(13))
        .monospacedDigit()
        .foregroundStyle(color)
        .lineLimit(1)
    }
}

/// The saved instructions changed while someone was writing. Neither text is
/// replaced until they choose.
private struct WorkspaceContextConflictLine: View {
    let draft: WorkspaceContextDraft

    var body: some View {
        HStack(spacing: 16) {
            Label("The saved instructions changed somewhere else.", systemImage: "exclamationmark.triangle")
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.black)
                .lineLimit(1)
            Spacer(minLength: 0)
            WorkspacePageVerb("Use the saved text") { draft.useSavedText() }
            WorkspacePageVerb("Keep mine") { draft.keepDraft() }
        }
        .frame(maxWidth: WorkspacePageLayout.columnWidth)
        .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(Stanford.statusWarn.opacity(Stanford.fillTint))
    }
}

/// A change that is not in the store. What was written is still on the page.
private struct WorkspaceContextFailureLine: View {
    let draft: WorkspaceContextDraft

    var body: some View {
        WorkspaceCapabilityFailureLine(text: WorkspaceContextSaver.notSaved) { draft.hideFailedSaves() }
            // The same words again are another failure.
            .id(draft.failedSaves)
            .frame(maxWidth: WorkspacePageLayout.columnWidth)
            .padding(.horizontal, WorkspacePageLayout.horizontalPadding)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
    }
}

struct WorkspaceContextButtonStyle: ButtonStyle {
    let isPrimary: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Stanford.radiusMedium, style: .continuous)
        configuration.label
            .font(Stanford.ui(13, weight: .semibold))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .foregroundStyle(textColor)
            .background(fill, in: shape)
            .overlay { if !isPrimary { shape.strokeBorder(Stanford.workspaceBorder) } }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }

    private var textColor: Color {
        guard isEnabled else { return Stanford.textTertiary }
        return isPrimary ? Stanford.workspaceTileText : Stanford.black
    }

    private var fill: Color {
        guard isPrimary else { return Stanford.cardBackground }
        return isEnabled ? Stanford.workspaceAccent : Color.primary.opacity(Stanford.fillSoft)
    }
}
