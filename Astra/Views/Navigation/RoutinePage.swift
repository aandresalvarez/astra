import SwiftData
import SwiftUI
import ASTRAModels

/// One routine: what it does, its last runs, and how it runs.
struct RoutinePage: View {
    let routine: TaskSchedule
    let workspace: Workspace
    let state: RoutinePagesState
    /// What is on in the workspace, nil while it is read.
    let capabilities: [WorkspaceHomeCapabilityRow]?
    let actions: RoutinePageActions
    let changes: Int
    @Environment(\.modelContext) private var modelContext
    @Environment(\.isWorkspaceArchived) private var isArchived
    @Environment(\.capabilityAttention) private var attention

    var body: some View {
        // A removed routine runs this body once more before it leaves the screen,
        // and each part of it that reads the routine.
        if routine.isLive, workspace.isLive { liveBody } else { Color.clear }
    }

    private var editor: RoutineEditor { RoutineEditor(modelContext: modelContext) }

    private var liveBody: some View {
        let words = RoutineWords()
        let runs = state.runs.runs(of: routine)
        let stop = RoutineStop.current(of: routine, in: workspace, state: state, attention: attention)
        return WorkspacePage {
            RoutineFailureLine(state: state, workspaceID: workspace.id)
            if let stop { RoutineStopNotice(stop: stop, openCapabilities: actions.openCapabilities) }
            RoutineTitle(name: routine.name, line: line(words: words, hasRuns: !runs.isEmpty, stop: stop)) {
                if !isArchived { RoutineSwitch(routine: routine, state: state, workspaceID: workspace.id) }
            }
            RoutineRequestPart(routine: routine, workspace: workspace, state: state, editor: editor, openTask: actions.openTask)
            RoutineRunsPart(
                runs: runs, answers: routine.answers, ranBefore: routine.lastFiredAt, stop: stop, words: words
            ) { id in
                if let task = actions.task(id) { actions.openTask(task) }
            }
            howItRuns(words)
            RoutineAdvancedPart(routine: routine, state: state, workspaceID: workspace.id, editor: editor)
            if !isArchived { RoutineRemoval(name: routine.name, remove: remove) }
        }
    }

    private func line(words: RoutineWords, hasRuns: Bool, stop: RoutineStop?) -> String {
        let now = Date()
        let timing = RoutineTiming(routine)
        return RoutineStateLine(
            isArchived: isArchived, isOn: routine.isEnabled, isOnce: timing.every == .once,
            hasRun: hasRuns || routine.lastFiredAt != nil, stop: stop, when: words.when(timing),
            next: (routine.nextRun(now: now) ?? timing.next(after: now)).map { words.next($0, now: now) }
        ).text
    }

    private func howItRuns(_ words: RoutineWords) -> some View {
        CapabilityPart(RoutinePageText.howItRuns) {
            RoutineTimingRow(routine: routine, state: state, workspaceID: workspace.id, editor: editor, words: words)
            RoutineAnswersRow(answers: Binding(of: routine, get: { routine.answers }, set: setAnswers))
                .id(state.failureCount)
            if routine.namedSkillIDs.isEmpty {
                RoutineCanUseRow(
                    capabilities: capabilities, getsWrittenSkills: routine.agent == .asInNewTasks,
                    openCapabilities: actions.openCapabilities
                )
            } else {
                RoutineChosenSkillsRow(
                    routine: routine, workspace: workspace, openCapabilities: actions.openCapabilities,
                    useSkillsOfWorkspace: useSkillsOfWorkspace
                )
            }
            RoutineNameRow(routine: routine, state: state, workspaceID: workspace.id, editor: editor)
        }
    }

    private func setAnswers(_ answers: RoutineAnswers) {
        guard routine.isLive else { return }
        state.change(in: workspace.id) { try editor.setAnswers(answers, of: routine) }
    }

    private func useSkillsOfWorkspace() {
        guard routine.isLive else { return }
        state.change(in: workspace.id) { try editor.useSkillsOfWorkspace(routine) }
    }

    private func remove() {
        guard routine.isLive, workspace.isLive else { return }
        let id = workspace.id
        if state.change(in: id, { try editor.remove(routine) }) { state.showList(in: id) }
    }
}

/// The name of a page and its state, with the switch of an open routine.
struct RoutineTitle<Trailing: View>: View {
    private let name: String
    private let line: String
    private let trailing: Trailing

    init(name: String, line: String, @ViewBuilder trailing: () -> Trailing) {
        self.name = name
        self.line = line
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(Stanford.pageTitle(24))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Text(line)
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing.padding(.top, 7)
        }
    }
}

/// The request, which can be changed where it stands.
private struct RoutineRequestPart: View {
    let routine: TaskSchedule
    let workspace: Workspace
    let state: RoutinePagesState
    let editor: RoutineEditor
    let openTask: (AgentTask) -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if routine.isLive, workspace.isLive { liveBody }
    }

    private var liveBody: some View {
        let isEdited = !isArchived && state.isEdited(routine, in: workspace.id)
        return CapabilityPart(RoutinePageText.request) {
            VStack(alignment: .leading, spacing: 10) {
                RoutineRequestEditor(
                    label: RoutinePageText.request, hint: RoutinePageText.requestHint, text: text, isEditable: !isArchived
                )
                if isEdited { buttons }
                // A run of a template gets only the text of the template.
                if !routine.runsATemplate, !routine.conversationContext.isEmpty {
                    RoutineConversationLine(sourceTaskID: routine.sourceTaskID, workspace: workspace, open: openTask)
                }
            }
            .padding(.vertical, 14)
        }
        .background {
            // The shelf beside the page can have a Save button with ⌘S too.
            if isEdited { WorkspaceFilesSaveKey(hasUnsavedText: { true }, onSave: save) }
        }
    }

    /// An archived workspace shows what is saved. The rest waits for the restore.
    private var text: Binding<String> {
        let workspaceID = workspace.id
        return Binding(
            of: routine, get: { isArchived ? routine.requestText : state.request(of: routine, in: workspaceID) },
            set: { if !isArchived { state.setRequest($0, of: routine, in: workspaceID) } }
        )
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Text(RoutinePageText.nextRunUsesIt)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
            Spacer(minLength: 0)
            CapabilityQuietButton("Cancel") {
                state.setRequest(routine.requestText, of: routine, in: workspace.id)
            }
            CapabilityPrimaryButton("Save", action: save)
                .pageShortcut("s")
                .disabled(!RoutinePagesState.canSave(state.request(of: routine, in: workspace.id)))
                .help("Save (⌘S)")
        }
    }

    private func save() {
        guard routine.isLive, workspace.isLive else { return }
        state.saveRequest(of: routine, in: workspace.id, with: editor)
    }
}

/// When it runs. What waits here for a time to come goes away with the page.
private struct RoutineTimingRow: View {
    let routine: TaskSchedule
    let state: RoutinePagesState
    let workspaceID: UUID
    let editor: RoutineEditor
    let words: RoutineWords
    @State private var edit = RoutineTimingEdit()
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if routine.isLive {
            let waiting = isArchived ? nil : edit.waiting
            RoutineWhenRow(
                timing: Binding(of: routine, get: { waiting ?? RoutineTiming(routine) }, set: change), words: words,
                error: waiting == nil ? nil : RoutinePageText.timeHasPassed
            )
            .id(state.failureCount)
        }
    }

    private func change(_ timing: RoutineTiming) {
        guard routine.isLive else { return }
        let now = Date()
        guard let timing = edit.take(timing, saved: RoutineTiming(routine), now: now) else { return }
        state.change(in: workspaceID) { try editor.setTiming(timing, of: routine, now: now) }
    }
}

private struct RoutineNameRow: View {
    let routine: TaskSchedule
    let state: RoutinePagesState
    let workspaceID: UUID
    let editor: RoutineEditor
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if routine.isLive { liveBody }
    }

    private var liveBody: some View {
        CapabilityFormRow("Name", detail: RoutinePageText.nameDetail) {
            if isArchived {
                RoutineValueText(routine.name)
            } else {
                let name = routine.name
                CapabilityCommitField(
                    "Name", prompt: RoutineWords.name(from: routine.requestText), value: name, save: rename,
                    onLateFailure: { [state, workspaceID] reason in
                        state.fail(RoutinePageText.nameNotSaved(name, reason), in: workspaceID)
                    }
                )
            }
        }
    }

    private func rename(_ name: String) -> String? {
        guard routine.isLive else { return nil }
        do {
            try editor.rename(routine, to: name)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// "Remove this routine", and the question in its place.
private struct RoutineRemoval: View {
    let name: String
    let remove: () -> Void
    @State private var isAsking = false

    var body: some View {
        if isAsking {
            CapabilityQuestion(
                question: RoutinePageText.removeQuestion(name), effects: RoutinePageText.removeEffect, verb: "Remove",
                cancel: { isAsking = false },
                confirm: {
                    isAsking = false
                    remove()
                }
            )
        } else {
            WorkspacePageVerb(RoutinePageText.remove) { isAsking = true }
        }
    }
}
