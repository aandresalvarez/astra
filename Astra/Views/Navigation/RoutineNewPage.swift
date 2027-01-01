import SwiftData
import SwiftUI
import ASTRAModels

/// A new routine, or a task that shall repeat. Nothing exists before "Save
/// routine".
struct RoutineNewPage: View {
    let workspace: Workspace
    let state: RoutinePagesState
    let actions: RoutinePageActions
    let dayChanges: Int
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        if workspace.isLive, let draft = state.draft(in: workspace.id) { page(draft) } else { Color.clear }
    }

    private func page(_ draft: RoutineDraft) -> some View {
        let words = RoutineWords()
        return WorkspacePage {
            RoutineFailureLine(state: state, workspaceID: workspace.id)
            RoutineTitle(
                name: RoutinePageText.title(repeats: draft.source != nil),
                line: draft.source.map { RoutinePageText.repeatDetail($0.title) } ?? RoutinePageText.newDetail
            ) { EmptyView() }
            CapabilityPart(RoutinePageText.request) {
                RoutineRequestEditor(
                    label: RoutinePageText.request, hint: RoutinePageText.newHint, text: binding(\.request),
                    lines: 3...12, startsWithCursor: draft.request.isEmpty
                )
                .padding(.vertical, 14)
            }
            CapabilityPart(RoutinePageText.howItRuns) {
                RoutineWhenRow(timing: binding(\.timing), words: words)
                RoutineAnswersRow(answers: binding(\.answers), repeatsTask: draft.source != nil)
                CapabilityFormRow("Name", detail: RoutinePageText.nameDetail) {
                    CapabilityTextField(
                        "Name",
                        prompt: draft.canSave ? RoutineWords.name(from: draft.request) : RoutinePageText.nameHint,
                        text: binding(\.name), onSubmit: save
                    )
                }
            }
            buttons(draft, words: words)
        }
    }

    private func buttons(_ draft: RoutineDraft, words: RoutineWords) -> some View {
        HStack(spacing: 8) {
            CapabilityPrimaryButton(RoutinePageText.save, action: save)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!Self.canSave(draft, now: Date()))
                .help("\(RoutinePageText.save) (⌘Return)")
            CapabilityQuietButton("Cancel", action: cancel)
            if let note = Self.note(of: draft, now: Date(), next: { words.next($0) }) {
                Text(note)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// One that shall run once must have its time to come.
    static func canSave(_ draft: RoutineDraft, now: Date) -> Bool {
        draft.canSave && !draft.timing.hasPassed(now: now)
    }

    /// Beside the buttons: when it runs first, or why it cannot be saved.
    static func note(of draft: RoutineDraft, now: Date, next: (Date) -> String) -> String? {
        if draft.timing.hasPassed(now: now) { return RoutinePageText.timeHasPassed }
        guard draft.canSave else { return nil }
        return draft.timing.next(after: now).map { RoutinePageText.firstRun(next($0)) }
    }

    private func binding<Value>(_ part: WritableKeyPath<RoutineDraft, Value>) -> Binding<Value> {
        Binding(
            get: { (state.draft(in: workspace.id) ?? RoutineDraft())[keyPath: part] },
            set: { value in
                guard workspace.isLive, var draft = state.draft(in: workspace.id) else { return }
                draft[keyPath: part] = value
                state.setDraft(draft, in: workspace.id)
            }
        )
    }

    private func save() {
        guard workspace.isInUse, let draft = state.draft(in: workspace.id), Self.canSave(draft, now: Date()) else { return }
        let id = workspace.id
        var saved: TaskSchedule?
        state.change(in: id) { saved = try RoutineEditor(modelContext: modelContext).create(draft, in: workspace) }
        if let saved { state.finishDraft(as: saved.id, in: id) }
    }

    private func cancel() {
        let source = state.draft(in: workspace.id)?.source
        state.dropDraft(in: workspace.id)
        if let task = RoutineSourceTask.find(source?.taskID, in: workspace, modelContext: modelContext) {
            actions.openTask(task)
        }
    }
}
