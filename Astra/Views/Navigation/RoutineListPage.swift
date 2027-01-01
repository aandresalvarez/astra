import SwiftUI
import ASTRAModels

/// Every routine of a workspace, or what one can do while there is none.
struct RoutineListPage: View {
    let workspace: Workspace
    let state: RoutinePagesState
    let changes: Int
    @Environment(\.isWorkspaceArchived) private var isArchived
    @Environment(\.capabilityAttention) private var attention

    var body: some View {
        if workspace.isLive { page }
    }

    private var page: some View {
        let routines = workspace.schedules.filter(\.isLive).sorted { $0.name < $1.name }
        let copy = WorkspaceSectionPageCopy.routines
        return WorkspacePage {
            RoutineFailureLine(state: state, workspaceID: workspace.id)
            WorkspacePageHeader(
                title: copy.title, detail: copy.detail(isEmpty: routines.isEmpty, isArchived: isArchived)
            ) {
                if !isArchived { addButton(copy.addTitle) }
            }
            if !routines.isEmpty {
                WorkspacePageCard {
                    ForEach(routines) { routine in
                        // The list asks for a row again by itself.
                        if routine.isLive, workspace.isLive {
                            RoutineRow(
                                routine: routine, workspaceID: workspace.id, state: state,
                                stop: RoutineStop.current(of: routine, in: workspace, state: state, attention: attention),
                                isFirst: routine === routines.first, changes: changes
                            )
                        }
                    }
                }
            } else if !isArchived {
                RoutineExamples()
            }
        }
    }

    private func addButton(_ title: String) -> some View {
        HStack(spacing: 10) {
            // The button goes on with it.
            if state.hasUnsavedDraft(in: workspace.id) { WorkspaceSectionEditedMark(showsWord: true) }
            WorkspaceSectionAddButton(title: title) { state.showNew(in: workspace.id) }
        }
    }
}

/// Guides and not buttons: each of them needs the words of the person.
private struct RoutineExamples: View {
    var body: some View {
        CapabilityPart(RoutinePageText.examplesTitle, detail: RoutinePageText.examplesDetail) {
            ForEach(RoutinePageText.examples, id: \.self) { example in
                if example != RoutinePageText.examples.first { Divider() }
                Text(example)
                    .font(Stanford.ui(15))
                    .foregroundStyle(Stanford.black)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            }
        }
    }
}

/// One routine: when it runs, how its last run ended, and its switch.
struct RoutineRow: View {
    let routine: TaskSchedule
    let workspaceID: UUID
    let state: RoutinePagesState
    let stop: RoutineStop?
    let isFirst: Bool
    let changes: Int
    @Environment(\.isWorkspaceArchived) private var isArchived

    static let height: CGFloat = 60

    var body: some View {
        if routine.isLive { liveBody }
    }

    private var liveBody: some View {
        let words = RoutineWords()
        let status = RoutineRowStatus(
            isOn: routine.isEnabled, stop: stop, last: state.runs.runs(of: routine).first,
            ranBefore: routine.lastFiredAt, past: { words.past($0) }
        )
        return VStack(spacing: 0) {
            if !isFirst { Divider().padding(.leading, 32) }
            HStack(spacing: 12) {
                Button(action: open) {
                    HStack(spacing: 12) {
                        summary(words)
                        Spacer(minLength: 0)
                        if state.isEdited(routine, in: workspaceID) { WorkspaceSectionEditedMark(showsWord: true) }
                        RoutineRowStatusView(status: status)
                    }
                    .frame(minHeight: Self.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                if !isArchived {
                    RoutineSwitch(routine: routine, state: state, workspaceID: workspaceID)
                } else if !routine.isEnabled {
                    // The ones that were on run again after the restore.
                    RoutineValueText("Off")
                }
                // The same action as the row, for a pointer that aims at the
                // arrow. Keyboard and VoiceOver already have the row.
                Button(action: open) {
                    CapabilityChevron().frame(height: Self.height).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityHidden(true)
            }
        }
    }

    private func summary(_ words: RoutineWords) -> some View {
        HStack(spacing: 12) {
            Image(systemName: WorkspaceSection.routines.symbolName)
                .font(Stanford.ui(14))
                .foregroundStyle(Stanford.textSecondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(routine.name)
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                Text(words.when(RoutineTiming(routine)))
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
            }
            .lineLimit(1)
        }
        .opacity(routine.isEnabled ? 1 : 0.7)
    }

    private func open() { state.showRoutine(routine.id, in: workspaceID) }
}

/// A narrow page keeps only the icon, with the words in its tooltip.
private struct RoutineRowStatusView: View {
    let status: RoutineRowStatus

    var body: some View {
        if status.symbolName == nil {
            text
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    icon
                    text
                }
                .help(status.help)
                icon.help(status.help.isEmpty ? status.text : "\(status.text)\n\(status.help)")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.text)
        }
    }

    private var text: some View {
        Text(status.text)
            .font(Stanford.ui(13))
            .foregroundStyle(status.needsPerson ? Stanford.black : Stanford.textSecondary)
            .lineLimit(1)
    }

    private var icon: some View {
        Image(systemName: status.symbolName ?? "")
            .font(Stanford.ui(13))
            .foregroundStyle(status.color)
    }
}
