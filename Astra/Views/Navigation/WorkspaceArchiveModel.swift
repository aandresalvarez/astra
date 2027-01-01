import SwiftUI
import ASTRAModels

/// What the window shows of a workspace, to come back to it.
enum WorkspaceArchivePlace {
    case section(WorkspaceSection)
    case task(AgentTask)
}

/// What the window does for `WorkspaceArchiveModel`. The rules are tested with
/// others in their place, without a window.
@MainActor
struct WorkspaceArchiveActions {
    /// What stops when the workspace is archived.
    var work: (Workspace) -> WorkspaceArchiveWork = { _ in WorkspaceArchiveWork() }
    var contents: (Workspace) -> WorkspaceArchiveContents = { _ in WorkspaceArchiveContents() }
    /// Documents of the workspace with text that is not saved.
    var unsavedWork: (Workspace) -> WorkspaceUnsavedWork = { _ in WorkspaceUnsavedWork() }
    /// These three return whether the change is saved.
    var archive: (Workspace) -> Bool = { _ in false }
    var restore: (Workspace) -> Bool = { _ in false }
    var delete: (Workspace) -> Bool = { _ in false }
    /// Nil while the window shows something else.
    var place: (Workspace) -> WorkspaceArchivePlace? = { _ in nil }
    /// The workspace is archived now: closes what runs in its shelf, and goes
    /// to another workspace when this one is open.
    var leave: (Workspace) -> Void = { _ in }
    var open: (Workspace, WorkspaceArchivePlace) -> Void = { _, _ in }
}

/// The question of a sheet. It holds the words and not only the workspace: the
/// sheet is still on screen while it closes, and after a deletion nothing of
/// the workspace can be read any more.
@MainActor
struct WorkspaceArchiveQuestion: Identifiable {
    enum Kind: Equatable {
        case archive(lines: [String])
        case deleteForever(deletes: [String], stays: [String])
    }

    let id = UUID()
    let kind: Kind
    let workspace: Workspace
    let name: String
    /// Only the question before deleting has any: archiving loses no text.
    var unsavedWork = WorkspaceUnsavedWork()
}

/// Archive, Restore and "Delete forever" for one window: the question that is
/// open, the note at the bottom of the bar, and what comes after each answer.
///
/// `TaskLifecycleCoordinator` changes the store. This only decides when to ask
/// and what to say.
@MainActor
@Observable
final class WorkspaceArchiveModel {
    /// What just happened, with the way back when there is one.
    struct Note: Equatable, Identifiable {
        let id: Int
        let text: String
        let canUndo: Bool
    }

    struct Failure: Equatable {
        let title: String
        let message: String

        static let notArchived = Failure(title: WorkspaceArchiveWords.notArchivedTitle, message: WorkspaceArchiveWords.notArchived)
        static let notRestored = Failure(title: WorkspaceArchiveWords.notRestoredTitle, message: WorkspaceArchiveWords.notRestored)
        static let notDeleted = Failure(title: WorkspaceArchiveWords.notDeletedTitle, message: WorkspaceArchiveWords.notDeleted)
    }

    static let archivedNoteTime: Duration = .seconds(12)
    static let deletedNoteTime: Duration = .seconds(8)

    /// Nil closes the sheet. Nothing was changed until the person answered.
    var question: WorkspaceArchiveQuestion?
    var failure: Failure?
    private(set) var note: Note?

    @ObservationIgnored private(set) var actions: WorkspaceArchiveActions
    @ObservationIgnored private var connections = 0
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
    @ObservationIgnored private var archived: (workspace: Workspace, place: WorkspaceArchivePlace)?
    @ObservationIgnored private var lastNoteID = 0
    @ObservationIgnored private(set) var noteTimer: Task<Void, Never>?

    init(
        actions: WorkspaceArchiveActions? = nil,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.actions = actions ?? WorkspaceArchiveActions()
        self.sleep = sleep
    }

    /// The closures hold the window and the window holds this model, so they
    /// have to go when the window does. It can appear again before it says that
    /// it disappeared, which must not leave the new one without them.
    func connect(_ actions: WorkspaceArchiveActions) {
        self.actions = actions
        connections += 1
    }

    func disconnect() {
        connections -= 1
        if connections <= 0 {
            connections = 0
            actions = WorkspaceArchiveActions()
        }
    }

    // MARK: - Archive

    /// Asks only when something stops. Otherwise it is done at once: nothing is
    /// lost, and the note has the way back.
    func requestArchive(_ workspace: Workspace) {
        guard workspace.isLive, !workspace.isArchived else { return }
        let work = actions.work(workspace)
        guard !work.isEmpty else { return archive(workspace) }
        question = WorkspaceArchiveQuestion(
            kind: .archive(lines: WorkspaceArchiveWords.whileArchivedLines(
                work: work, tasks: actions.contents(workspace).tasks
            )),
            workspace: workspace, name: workspace.name
        )
    }

    private func archive(_ workspace: Workspace) {
        let place = actions.place(workspace)
        guard actions.archive(workspace) else {
            failure = .notArchived
            return
        }
        question = nil
        actions.leave(workspace)
        archived = (workspace, place ?? .section(.overview))
        show(WorkspaceArchiveWords.archivedNote(workspace.name), canUndo: true, for: Self.archivedNoteTime)
    }

    // MARK: - Restore

    /// Takes back the archiving that the note is about.
    func undo() {
        guard let archived else { return }
        guard archived.workspace.isLive else { return removeNote() }
        restore(archived.workspace, to: archived.place)
    }

    /// Opens its tasks, or keeps the task that is open.
    func restore(_ workspace: Workspace, keeping task: AgentTask? = nil) {
        guard workspace.isLive, workspace.isArchived else { return }
        restore(workspace, to: task.map(WorkspaceArchivePlace.task) ?? .section(.tasks))
    }

    private func restore(_ workspace: Workspace, to place: WorkspaceArchivePlace) {
        guard actions.restore(workspace) else {
            failure = .notRestored
            return
        }
        if archived?.workspace === workspace { removeNote() }
        actions.open(workspace, place)
    }

    // MARK: - Delete forever

    /// Offered only for an archived workspace, and never without the question.
    func requestDeleteForever(_ workspace: Workspace) {
        guard workspace.isLive, workspace.isArchived else { return }
        let contents = actions.contents(workspace)
        question = WorkspaceArchiveQuestion(
            kind: .deleteForever(
                deletes: WorkspaceArchiveWords.deletedLines(contents),
                stays: WorkspaceArchiveWords.keptLines(contents)
            ),
            workspace: workspace, name: workspace.name, unsavedWork: actions.unsavedWork(workspace)
        )
    }

    // MARK: - The answer

    /// The sheet stays open when the change is not saved, so that the person
    /// can try again.
    func confirm() {
        guard let question else { return }
        guard question.workspace.isLive else {
            self.question = nil
            return
        }
        switch question.kind {
        case .archive: archive(question.workspace)
        case .deleteForever: delete(question)
        }
    }

    /// A document that cannot be written keeps the workspace.
    func saveAndConfirm() {
        if let failure = question?.unsavedWork.save() {
            self.failure = Failure(title: failure.title, message: failure.reason)
        } else {
            confirm()
        }
    }

    private func delete(_ question: WorkspaceArchiveQuestion) {
        guard actions.delete(question.workspace) else {
            failure = .notDeleted
            return
        }
        self.question = nil
        archived = nil
        show(WorkspaceArchiveWords.deletedNote(question.name), canUndo: false, for: Self.deletedNoteTime)
    }

    // MARK: - The note

    private func show(_ text: String, canUndo: Bool, for time: Duration) {
        lastNoteID += 1
        let id = lastNoteID
        note = Note(id: id, text: text, canUndo: canUndo)
        noteTimer?.cancel()
        noteTimer = Task { [weak self, sleep] in
            await sleep(time)
            self?.expireNote(id)
        }
    }

    /// A note goes away with its own timer only: a newer one stays.
    func expireNote(_ id: Int) {
        guard note?.id == id else { return }
        removeNote()
    }

    private func removeNote() {
        note = nil
        archived = nil
    }
}
