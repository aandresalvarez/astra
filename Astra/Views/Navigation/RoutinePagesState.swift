import Foundation
import Observation
import ASTRAModels

/// Which page of its section "Routines" a workspace shows.
enum RoutineRoute: Hashable, Sendable {
    case list
    case routine(UUID)
    /// `from` is the task that the new routine repeats.
    case new(from: UUID?)
}

/// The page that is on screen. A routine that is gone has none.
@MainActor
enum RoutineOpenPage {
    case list
    case routine(TaskSchedule)
    case new(from: UUID?)
}

/// Where the person is in the routines of each workspace, and what they typed
/// there and did not save. It belongs to the window, so that a look at a task,
/// another section or another workspace loses nothing.
@MainActor
@Observable
final class RoutinePagesState {
    /// A routine that is not saved yet, and how its page opened.
    struct Draft: Equatable {
        var routine: RoutineDraft
        var start: RoutineDraft

        init(_ routine: RoutineDraft) {
            self.routine = routine
            start = routine
        }

        var taskID: UUID? { routine.source?.taskID }

        /// Whether it holds work of the person. A time that was chosen for no
        /// request is none.
        var isUnsaved: Bool {
            routine.request != start.request || routine.name != start.name
                || (routine != start && routine.canSave)
        }
    }

    private struct Unsaved: Equatable {
        var hasDraft = false
        var routines: Set<UUID> = []
    }

    private struct Failure: Equatable {
        let text: String
        /// A field can fail while its page closes. That is said on the next page.
        var wasSeen = false
    }

    private var routes: [UUID: RoutineRoute] = [:]
    /// The one used last at the end, and one at most for each task.
    private var drafts: [UUID: [Draft]] = [:]
    /// By workspace and routine: the text that is not saved.
    private var edits: [UUID: [UUID: String]] = [:]
    /// What the header needs of the two above. It changes once and not with
    /// each key, so the row is not built again while the person types.
    private var unsaved: [UUID: Unsaved] = [:]
    private var failures: [UUID: Failure] = [:]
    /// Changes when something was not saved: a control with this identity shows
    /// the saved value again.
    private(set) var failureCount = 0

    /// Up to date while a page of routines is on screen.
    let runs = RoutineRunsModel()
    /// Why last runs failed that nobody else follows. See `RoutineStopsFeed`.
    let stops = CapabilityStops()

    /// Every one that is in use, in all windows: quitting asks about the
    /// unsaved text in them.
    static var inUse: [RoutinePagesState] { registry.allObjects }
    private static let registry = NSHashTable<RoutinePagesState>.weakObjects()

    init() {
        // The table reads its older members while it adds one. Without its own
        // pool that keeps a closed one in memory until the turn ends.
        autoreleasepool { Self.registry.add(self) }
    }

    // MARK: Pages

    func openPage(in workspace: Workspace) -> RoutineOpenPage {
        switch routes[workspace.id] ?? .list {
        case .list:
            return .list
        case .routine(let id):
            return workspace.schedules.first { $0.isLive && $0.id == id }.map(RoutineOpenPage.routine) ?? .list
        case .new(let taskID):
            // The draft waits until the workspace is restored.
            return workspace.isArchived ? .list : .new(from: taskID)
        }
    }

    func route(in workspaceID: UUID) -> RoutineRoute { routes[workspaceID] ?? .list }

    func showList(in workspaceID: UUID) { move(to: .list, in: workspaceID) }

    func showRoutine(_ id: UUID, in workspaceID: UUID) { move(to: .routine(id), in: workspaceID) }

    /// "New routine". It goes on with what the person wrote before.
    func showNew(in workspaceID: UUID) {
        let kept = (drafts[workspaceID] ?? []).filter(\.isUnsaved)
        let draft = kept.last { $0.taskID == nil } ?? kept.last ?? Draft(RoutineDraft())
        show(draft, in: workspaceID)
    }

    /// "Repeat this task". What the person wrote for it before stays, with the
    /// conversation as it is now.
    func showNew(repeating source: RoutineSource, request: String, in workspaceID: UUID) {
        var draft = drafts[workspaceID]?.last { $0.taskID == source.taskID && $0.isUnsaved }
            ?? Draft(RoutineDraft(request: request, name: source.title, source: source))
        draft.routine.source = source
        draft.start.source = source
        show(draft, in: workspaceID)
    }

    private func show(_ draft: Draft, in workspaceID: UUID) {
        var others = (drafts[workspaceID] ?? []).filter { $0.taskID != draft.taskID }
        others.append(draft)
        drafts[workspaceID] = others
        move(to: .new(from: draft.taskID), in: workspaceID)
    }

    private func move(to route: RoutineRoute, in workspaceID: UUID) {
        if routes[workspaceID] != route { routes[workspaceID] = route }
        if let all = drafts[workspaceID] {
            let kept = all.filter { $0.isUnsaved || route == .new(from: $0.taskID) }
            if kept.count != all.count { drafts[workspaceID] = kept }
        }
        if failures[workspaceID]?.wasSeen == true { failures[workspaceID] = nil }
        refreshUnsaved(in: workspaceID)
    }

    /// A routine can be removed while its page is open, here or in another
    /// window.
    func forgetGone(in workspace: Workspace) {
        let ids = Set(workspace.schedules.filter(\.isLive).map(\.id))
        if let typed = edits[workspace.id], typed.contains(where: { !ids.contains($0.key) }) {
            edits[workspace.id] = typed.filter { ids.contains($0.key) }
            refreshUnsaved(in: workspace.id)
        }
        if case .routine(let id) = routes[workspace.id], !ids.contains(id) { showList(in: workspace.id) }
    }

    // MARK: A new routine

    /// The one on screen.
    func draft(in workspaceID: UUID) -> RoutineDraft? {
        guard case .new(let taskID) = routes[workspaceID] else { return nil }
        return drafts[workspaceID]?.first { $0.taskID == taskID }?.routine
    }

    func setDraft(_ draft: RoutineDraft, in workspaceID: UUID) {
        guard case .new(let taskID) = routes[workspaceID],
              let index = drafts[workspaceID]?.firstIndex(where: { $0.taskID == taskID }),
              drafts[workspaceID]?[index].routine != draft else { return }
        drafts[workspaceID]?[index].routine = draft
        refreshUnsaved(in: workspaceID)
    }

    /// Throws the draft on screen away. The caller shows the task it came from,
    /// or else this is the list.
    func dropDraft(in workspaceID: UUID) {
        if case .new(let taskID) = routes[workspaceID] { drafts[workspaceID]?.removeAll { $0.taskID == taskID } }
        showList(in: workspaceID)
    }

    /// "Save routine", also for a draft that is not on screen: the one that
    /// repeats the task `taskID`, or that repeats none. Its page then shows the
    /// routine.
    func saveDraft(from taskID: UUID?, in workspace: Workspace, with editor: RoutineEditor) {
        let id = workspace.id
        guard let draft = drafts[id]?.first(where: { $0.taskID == taskID })?.routine else { return }
        var saved: TaskSchedule?
        guard change(in: id, { saved = try editor.create(draft, in: workspace) }), let saved else { return }
        drafts[id]?.removeAll { $0.taskID == taskID }
        if routes[id] == .new(from: taskID) { showRoutine(saved.id, in: id) } else { refreshUnsaved(in: id) }
    }

    // MARK: The text of an open routine

    func request(of routine: TaskSchedule, in workspaceID: UUID) -> String {
        edits[workspaceID]?[routine.id] ?? routine.requestText
    }

    func isEdited(_ routine: TaskSchedule, in workspaceID: UUID) -> Bool {
        unsaved[workspaceID]?.routines.contains(routine.id) == true
    }

    func setRequest(_ text: String, of routine: TaskSchedule, in workspaceID: UUID) {
        let edit = text == routine.requestText ? nil : text
        guard edits[workspaceID]?[routine.id] != edit else { return }
        edits[workspaceID, default: [:]][routine.id] = edit
        refreshUnsaved(in: workspaceID)
    }

    /// "Save" and ⌘S.
    func saveRequest(of routine: TaskSchedule, in workspaceID: UUID, with editor: RoutineEditor) {
        guard let text = edits[workspaceID]?[routine.id], Self.canSave(text) else { return }
        guard change(in: workspaceID, { try editor.setRequest(text, of: routine) }) else { return }
        edits[workspaceID]?[routine.id] = nil
        refreshUnsaved(in: workspaceID)
    }

    static func canSave(_ request: String) -> Bool { RoutineDraft(request: request).canSave }

    // MARK: What is not saved

    /// For the mark at the section, like the one of Context.
    func hasUnsavedText(in workspace: Workspace) -> Bool {
        guard let unsaved = unsaved[workspace.id] else { return false }
        return unsaved.hasDraft
            || workspace.schedules.contains { $0.isLive && unsaved.routines.contains($0.id) }
    }

    func hasUnsavedDraft(in workspaceID: UUID) -> Bool { unsaved[workspaceID]?.hasDraft == true }

    var workspaceIDsWithUnsavedText: Set<UUID> { Set(unsaved.filter { $0.value != Unsaved() }.keys) }

    func unsavedDrafts(in workspaceID: UUID) -> [RoutineDraft] {
        (drafts[workspaceID] ?? []).filter(\.isUnsaved).map(\.routine)
    }

    /// After the person said that it can go. The page on screen starts again.
    func discardUnsavedText() {
        for id in workspaceIDsWithUnsavedText {
            edits[id] = nil
            drafts[id] = drafts[id]?.filter { routes[id] == .new(from: $0.taskID) }.map { Draft($0.start) }
            refreshUnsaved(in: id)
        }
    }

    private func refreshUnsaved(in workspaceID: UUID) {
        let new = Unsaved(
            hasDraft: (drafts[workspaceID] ?? []).contains(where: \.isUnsaved),
            routines: Set((edits[workspaceID] ?? [:]).keys)
        )
        if new != unsaved[workspaceID] ?? Unsaved() { unsaved[workspaceID] = new }
    }

    // MARK: Failures

    func failure(in workspaceID: UUID) -> String? { failures[workspaceID]?.text }

    func fail(_ text: String, in workspaceID: UUID) {
        failures[workspaceID] = Failure(text: text)
        failureCount += 1
    }

    func sawFailure(in workspaceID: UUID) {
        if failures[workspaceID]?.wasSeen == false { failures[workspaceID]?.wasSeen = true }
    }

    func hideFailure(in workspaceID: UUID) { failures[workspaceID] = nil }

    /// Saves one change of a control. What could not be saved is said at the
    /// top of the page.
    @discardableResult
    func change(in workspaceID: UUID, _ save: () throws -> Void) -> Bool {
        do {
            try save()
            if failures[workspaceID] != nil { failures[workspaceID] = nil }
            return true
        } catch {
            fail(RoutinePageText.notSaved(error), in: workspaceID)
            return false
        }
    }
}
