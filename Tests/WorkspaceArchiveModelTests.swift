import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// When a window asks before it archives or deletes a workspace, what it says
/// after, and where it goes.
@Suite("Workspace archive model")
@MainActor
struct WorkspaceArchiveModelTests {
    /// Stands for the window and the store. A sleeper lets a test end the time
    /// of a note itself.
    @MainActor
    private final class Window {
        let container: ModelContainer
        let study: Workspace
        let other: Workspace
        var work = WorkspaceArchiveWork()
        var contents = WorkspaceArchiveContents(tasks: 12, folders: ["study"])
        var unsavedWork = WorkspaceUnsavedWork()
        var saves = true
        var place: WorkspaceArchivePlace?
        var left: [String] = []
        var opened: [String] = []
        var deleted: [String] = []
        private(set) var model: WorkspaceArchiveModel!

        init(sleep: @escaping @Sendable (Duration) async -> Void = { _ in try? await Task.sleep(for: .seconds(3_600)) }) throws {
            container = try ModelContainer(
                for: ASTRASchema.current, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            study = Workspace(name: "Study", primaryPath: "/tmp/example/study")
            other = Workspace(name: "Other", primaryPath: "/tmp/example/other")
            [study, other].forEach(container.mainContext.insert)
            try container.mainContext.save()
            model = WorkspaceArchiveModel(actions: actions, sleep: sleep)
        }

        private var actions: WorkspaceArchiveActions {
            WorkspaceArchiveActions(
                work: { [unowned self] _ in work },
                contents: { [unowned self] _ in contents },
                unsavedWork: { [unowned self] _ in unsavedWork },
                archive: { [unowned self] in change($0, to: Date()) },
                restore: { [unowned self] in change($0, to: nil) },
                delete: { [unowned self] workspace in
                    guard saves else { return false }
                    deleted.append(workspace.name)
                    container.mainContext.delete(workspace)
                    return (try? container.mainContext.save()) != nil
                },
                place: { [unowned self] _ in place },
                leave: { [unowned self] in left.append($0.name) },
                open: { [unowned self] workspace, place in
                    switch place {
                    case .section(let section): opened.append("\(workspace.name): \(section.title)")
                    case .task(let task): opened.append("\(workspace.name): \(task.title)")
                    }
                }
            )
        }

        private func change(_ workspace: Workspace, to date: Date?) -> Bool {
            guard saves else { return false }
            workspace.archivedAt = date
            return true
        }
    }

    // MARK: Archive

    @Test("Without work it is archived at once, with a note that takes it back")
    func archivesAtOnce() throws {
        let window = try Window()
        window.model.requestArchive(window.study)

        #expect(window.model.question == nil)
        #expect(window.study.isArchived)
        #expect(window.left == ["Study"])
        #expect(window.model.note?.text == "Study archived")
        #expect(window.model.note?.canUndo == true)
    }

    @Test("With work it asks first, and nothing changes until the answer", arguments: [
        WorkspaceArchiveWork(runningTasks: 1), WorkspaceArchiveWork(waitingTasks: 1), WorkspaceArchiveWork(routines: 1)
    ])
    func asksWhenSomethingStops(work: WorkspaceArchiveWork) throws {
        let window = try Window()
        window.work = work
        window.model.requestArchive(window.study)

        let question = try #require(window.model.question)
        #expect(question.kind == .archive(lines: WorkspaceArchiveWords.whileArchivedLines(work: work, tasks: 12)))
        #expect(!window.study.isArchived)
        #expect(window.model.note == nil)

        window.model.confirm()
        #expect(window.model.question == nil)
        #expect(window.study.isArchived)
        #expect(window.model.note?.text == "Study archived")
    }

    @Test("Undo restores the workspace and opens it where the person was")
    func undoGoesBack() throws {
        let window = try Window()
        window.place = .section(.context)
        window.model.requestArchive(window.study)
        window.model.undo()

        #expect(!window.study.isArchived)
        #expect(window.opened == ["Study: Context"])
        #expect(window.model.note == nil)
        // The note is gone, and so is what it could take back.
        window.model.undo()
        #expect(window.opened.count == 1)
    }

    @Test("Undo opens the task that was open")
    func undoOpensTheTask() throws {
        let window = try Window()
        let task = AgentTask(title: "Summary", goal: "Summary", workspace: window.study)
        window.container.mainContext.insert(task)
        window.place = .task(task)
        window.model.requestArchive(window.study)
        window.model.undo()
        #expect(window.opened == ["Study: Summary"])
    }

    @Test("Undo of a workspace archived from the bar, while another one was open, opens its Overview")
    func undoFromElsewhere() throws {
        let window = try Window()
        window.model.requestArchive(window.study)
        window.model.undo()
        #expect(window.opened == ["Study: Overview"])
    }

    @Test("The note is about the last one, and Undo takes back only that one")
    func secondArchiveTakesTheNote() throws {
        let window = try Window()
        window.model.requestArchive(window.study)
        let first = try #require(window.model.note)
        window.model.requestArchive(window.other)
        #expect(window.model.note?.text == "Other archived")

        // The time of the first note ends while the second one is on screen.
        window.model.expireNote(first.id)
        #expect(window.model.note?.text == "Other archived")

        window.model.undo()
        #expect(window.study.isArchived)
        #expect(!window.other.isArchived)
    }

    @Test("A note goes away when its time is over, and Undo goes with it")
    func noteExpires() async throws {
        let times = Times()
        let window = try Window(sleep: { times.add($0) })
        window.model.requestArchive(window.study)
        await window.model.noteTimer?.value

        #expect(times.all == [WorkspaceArchiveModel.archivedNoteTime])
        #expect(window.model.note == nil)
        window.model.undo()
        #expect(window.study.isArchived)
        #expect(window.opened.isEmpty)
    }

    @Test("When it is not saved the window stays where it is and says so")
    func archiveNotSaved() throws {
        let window = try Window()
        window.saves = false
        window.work = WorkspaceArchiveWork(runningTasks: 1)
        window.model.requestArchive(window.study)
        window.model.confirm()

        #expect(window.model.failure == .notArchived)
        #expect(window.model.question != nil)
        #expect(window.model.note == nil)
        #expect(window.left.isEmpty)

        // The sheet is still there for a second try.
        window.saves = true
        window.model.confirm()
        #expect(window.model.question == nil)
        #expect(window.study.isArchived)
    }

    @Test("An archived workspace is not archived again")
    func archivedOnce() throws {
        let window = try Window()
        window.study.archivedAt = Date()
        window.work = WorkspaceArchiveWork(runningTasks: 1)
        window.model.requestArchive(window.study)
        #expect(window.model.question == nil)
        #expect(window.model.note == nil)
    }

    // MARK: Restore

    @Test("Restore opens the board, or keeps the task that is open")
    func restore() throws {
        let window = try Window()
        window.study.archivedAt = Date()
        window.model.restore(window.study)
        #expect(!window.study.isArchived)

        let task = AgentTask(title: "Summary", goal: "Summary", workspace: window.study)
        window.container.mainContext.insert(task)
        window.study.archivedAt = Date()
        window.model.restore(window.study, keeping: task)
        #expect(window.opened == ["Study: Tasks", "Study: Summary"])

        // There is nothing to restore in a workspace in use.
        window.model.restore(window.study)
        #expect(window.opened.count == 2)
    }

    @Test("A restore that is not saved opens nothing and keeps the note")
    func restoreNotSaved() throws {
        let window = try Window()
        window.model.requestArchive(window.study)
        window.saves = false
        window.model.undo()
        #expect(window.model.failure == .notRestored)
        #expect(window.model.note != nil)
        #expect(window.study.isArchived)
        #expect(window.opened.isEmpty)
    }

    // MARK: Delete forever

    @Test("Deleting always asks, and only for an archived workspace")
    func deleteAsks() throws {
        let window = try Window()
        window.model.requestDeleteForever(window.study)
        #expect(window.model.question == nil)

        window.study.archivedAt = Date()
        window.model.requestDeleteForever(window.study)
        let question = try #require(window.model.question)
        #expect(question.kind == .deleteForever(
            deletes: WorkspaceArchiveWords.deletedLines(window.contents),
            stays: WorkspaceArchiveWords.keptLines(window.contents)
        ))
        #expect(window.deleted.isEmpty)
    }

    @Test("After deleting, the note has no way back and its own time")
    func deleteForever() async throws {
        let times = Times()
        let window = try Window(sleep: { times.add($0) })
        window.study.archivedAt = Date()
        window.model.requestDeleteForever(window.study)
        window.model.confirm()

        #expect(window.deleted == ["Study"])
        #expect(window.model.question == nil)
        #expect(window.model.note == .init(id: 1, text: "Study deleted", canUndo: false))
        window.model.undo()
        #expect(window.opened.isEmpty)
        await window.model.noteTimer?.value
        #expect(times.all == [WorkspaceArchiveModel.deletedNoteTime])
        #expect(window.model.note == nil)
    }

    @Test("Deleting a workspace that was just archived leaves no Undo behind")
    func deleteAfterArchive() throws {
        let window = try Window()
        window.model.requestArchive(window.study)
        window.model.requestDeleteForever(window.study)
        window.model.confirm()
        window.model.undo()
        #expect(window.deleted == ["Study"])
        #expect(window.opened.isEmpty)
    }

    @Test("A deletion that is not saved keeps the question open")
    func deleteNotSaved() throws {
        let window = try Window()
        window.study.archivedAt = Date()
        window.saves = false
        window.model.requestDeleteForever(window.study)
        window.model.confirm()
        #expect(window.model.failure == .notDeleted)
        #expect(window.model.question != nil)
        #expect(window.model.note == nil)
    }

    @Test("A document that cannot be saved keeps the workspace")
    func unsavedDocuments() throws {
        let window = try Window()
        window.study.archivedAt = Date()
        var reason: String? = "The file could not be written."
        window.unsavedWork = WorkspaceUnsavedWork(items: [.init(name: "“notes.md”", save: { reason })])
        window.model.requestDeleteForever(window.study)
        window.model.saveAndConfirm()
        #expect(window.model.failure?.message == "The file could not be written.")
        #expect(window.deleted.isEmpty)

        reason = nil
        window.model.saveAndConfirm()
        #expect(window.deleted == ["Study"])
    }

    @Test("A question about a workspace that another window deleted closes")
    func questionAboutNothing() throws {
        let window = try Window()
        window.study.archivedAt = Date()
        window.model.requestDeleteForever(window.study)
        window.container.mainContext.delete(window.study)
        try window.container.mainContext.save()
        window.model.confirm()
        #expect(window.model.question == nil)
        #expect(window.model.failure == nil)
        #expect(window.deleted.isEmpty)
    }

    // MARK: The window

    @Test("A window that appears again before it disappears keeps its actions")
    func connections() throws {
        let window = try Window()
        var asked = 0
        let actions = WorkspaceArchiveActions(work: { _ in
            asked += 1
            return WorkspaceArchiveWork(runningTasks: 1)
        })
        let model = WorkspaceArchiveModel()
        model.connect(actions)
        model.connect(actions)
        model.disconnect()
        model.requestArchive(window.study)
        #expect(asked == 1)

        model.disconnect()
        model.requestArchive(window.study)
        #expect(asked == 1)
    }

    @Test("The next workspace is the first one in use in the order of the bar")
    func nextWorkspace() {
        let first = Workspace(name: "Alpha", primaryPath: "/tmp/example/alpha")
        first.archivedAt = Date()
        let second = Workspace(name: "Beta", primaryPath: "/tmp/example/beta")
        #expect(WorkspaceBarList.firstInUse(ordered: [first, second])?.name == "Beta")
        #expect(WorkspaceBarList.firstInUse(ordered: [first]) == nil)
    }

    @Test("A page over all workspaces stays open, and the way back is the next workspace")
    func globalPageStays() {
        let archived = Workspace(name: "Alpha", primaryPath: "/tmp/example/alpha")
        let next = Workspace(name: "Beta", primaryPath: "/tmp/example/beta")
        let selection = SceneSelectionModel()
        selection.usesWorkspaceSections = true
        selection.openSection(.routines, in: archived)
        // Without such a page there is nothing behind it to change.
        selection.replaceWorkspaceBehindGlobalPage(with: next)
        #expect(selection.selectedWorkspace === archived)

        selection.openAllTasks()
        selection.replaceWorkspaceBehindGlobalPage(with: next)
        #expect(selection.globalPage == .allTasks)
        #expect(selection.selectedWorkspace === next)
        #expect(selection.workspaceSection == .overview)
    }
}

/// How long the notes asked to stay.
private final class Times: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Duration] = []

    func add(_ time: Duration) { lock.withLock { times.append(time) } }
    var all: [Duration] { lock.withLock { times } }
}
