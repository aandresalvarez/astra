import AppKit
import SwiftUI
import ASTRACore
import ASTRAModels

/// What most people leave as it is. It is closed until the person opens it.
struct RoutineAdvancedPart: View {
    let routine: TaskSchedule
    let state: RoutinePagesState
    let workspaceID: UUID
    let editor: RoutineEditor
    @State private var isOpen = false
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { isOpen.toggle() } label: { title }
                .buttonStyle(.plain)
                .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen, routine.isLive { card }
        }
    }

    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                .font(Stanford.ui(10, weight: .semibold))
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(RoutinePageText.advanced)
                .font(Stanford.ui(15, weight: .semibold))
            Text(RoutinePageText.advancedDetail)
                .font(Stanford.ui(13))
                .foregroundStyle(Stanford.textSecondary)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Stanford.black)
        .contentShape(Rectangle())
    }

    private var card: some View {
        WorkspacePageCard {
            CapabilityFormRow(RoutinePageText.agent, isFirst: true) {
                RoutineAgentMenu(agent: routine.agent) { agent in
                    save { try editor.setAgent(agent, of: routine) }
                } chooseTyped: { runtime, model in
                    save { try editor.setTypedModel(model, for: runtime, of: routine) }
                }
            }
            CapabilityFormRow(RoutinePageText.tokens, detail: RoutinePageText.tokensDetail) { tokens }
            RoutineFolderRows(paths: routine.routinePaths) { paths in
                save { try editor.setFolders(paths, of: routine) }
            }
            // A run of a template does not read them.
            if !routine.runsATemplate { notes }
        }
        .id(state.failureCount)
    }

    @ViewBuilder
    private var notes: some View {
        let notes = routine.routineDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isArchived {
            CapabilityFormRow(RoutinePageText.notes, detail: RoutinePageText.notesDetail) {
                CapabilityCommitField(
                    RoutinePageText.notes, prompt: RoutinePageText.notesHint, value: notes, isRequired: false,
                    lines: 1...6, save: saveNotes,
                    onLateFailure: { [state, workspaceID] reason in
                        state.fail(RoutinePageText.notesNotSaved(reason), in: workspaceID)
                    }
                )
            }
        } else if !notes.isEmpty {
            CapabilityFormRow(RoutinePageText.notes) { RoutineValueText(notes) }
        }
    }

    private func saveNotes(_ notes: String) -> String? {
        guard routine.isLive else { return nil }
        do {
            try editor.setNotes(notes, of: routine)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @ViewBuilder
    private var tokens: some View {
        let current = max(0, routine.tokenBudget)
        if isArchived {
            RoutineValueText(RoutinePageText.tokenLimit(current))
        } else {
            Picker(RoutinePageText.tokens, selection: Binding(
                get: { current }, set: { tokens in save { try editor.setTokenBudget(tokens, of: routine) } }
            )) {
                ForEach(Self.budgets(with: current), id: \.self) { Text(RoutinePageText.tokenLimit($0)).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
    }

    /// The ones of the composer. A limit that was set elsewhere stays.
    static func budgets(with current: Int) -> [Int] {
        let presets = TaskExecutionDefaults.budgetPresets
        return presets.contains(current) ? presets : (presets + [current]).sorted()
    }

    private func save(_ change: () throws -> Void) {
        guard routine.isLive else { return }
        state.change(in: workspaceID, change)
    }
}

/// The folders that only this routine gets, below the ones of the workspace.
private struct RoutineFolderRows: View {
    let paths: [String]
    let save: ([String]) -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        CapabilityFormRow(RoutinePageText.folders, detail: RoutinePageText.foldersDetail, valueWidth: nil) {
            if !isArchived { WorkspaceSectionAddButton(title: "Add folder", action: add).controlSize(.regular) }
        }
        ForEach(paths, id: \.self) { path in
            HStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(Stanford.ui(14))
                    .foregroundStyle(Stanford.textSecondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(Stanford.mono(12))
                    .foregroundStyle(Stanford.black)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Spacer(minLength: 8)
                if !isArchived {
                    WorkspaceSectionRowButton(symbolName: "xmark", help: "Remove this folder from the routine") {
                        save(paths.filter { $0 != path })
                    }
                }
            }
            .frame(minHeight: 36)
        }
        if !paths.isEmpty { Color.clear.frame(height: 6) }
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.message = "Choose folders that only this routine can use"
        panel.prompt = "Add"
        let paths = paths, save = save
        panel.begin { response in
            guard response == .OK else { return }
            let new = panel.urls.map(\.path).filter { !paths.contains($0) }
            if !new.isEmpty { save(paths + new) }
        }
    }
}
