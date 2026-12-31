import Foundation

/// The words of archiving, restoring and deleting a workspace.
enum WorkspaceArchiveWords {
    static let archive = "Archive"
    static let archiveWorkspace = "Archive workspace"
    static let restore = "Restore"
    static let deleteForever = "Delete forever"
    /// With dots where a question follows.
    static let askToDeleteForever = "Delete forever…"
    static let undo = "Undo"

    static let archiveSymbol = "archivebox"
    static let restoreSymbol = "arrow.uturn.backward"
    static let deleteSymbol = "trash"

    // MARK: - On screen

    static let bandTitle = "This workspace is archived."
    static let bandDetail = "You can read everything here. Nothing runs until you restore it."

    static func restoreToContinue(_ name: String) -> String { "Restore \(name) to continue this task." }

    static func archivedNote(_ name: String) -> String { "\(name) archived" }
    static func deletedNote(_ name: String) -> String { "\(name) deleted" }

    // MARK: - The question before archiving

    static func archiveQuestion(_ name: String) -> String { "Archive \(name)?" }
    static let archiveDetail = "You can restore it at any time."
    static let whileArchived = "While it is archived"

    /// - Parameter tasks: the ones the board shows. A draft is no task there.
    static func whileArchivedLines(work: WorkspaceArchiveWork, tasks: Int) -> [String] {
        var lines: [String] = []
        let stopping = [
            work.runningTasks == 0 ? nil : count(work.runningTasks, "running task"),
            work.waitingTasks == 0 ? nil : count(work.waitingTasks, "waiting task")
        ].compactMap { $0 }
        if !stopping.isEmpty {
            let isOne = work.runningTasks + work.waitingTasks == 1
            lines.append("\(stopping.joined(separator: " and ")) \(isOne ? "stops" : "stop").")
        }
        if work.routines > 0 {
            lines.append(work.routines == 1 ? "Its routine does not run." : "Its \(work.routines.formatted()) routines do not run.")
        }
        if tasks > 0 {
            lines.append("You can still read and find \(tasks == 1 ? "its task" : "its \(tasks.formatted()) tasks").")
        }
        lines.append("Its files stay where they are.")
        return lines
    }

    // MARK: - The question before deleting

    static func deleteQuestion(_ name: String) -> String { "Delete \(name) forever?" }
    static let deleteDetail = "You cannot undo this."
    static let deletes = "ASTRA deletes"
    static let stays = "Stays on this Mac"
    static let saveAndDelete = "Save and delete"

    static func deletedLines(_ contents: WorkspaceArchiveContents) -> [String] {
        var lines: [String] = []
        if contents.tasks > 0 {
            lines.append("\(count(contents.tasks, "task")), with \(contents.tasks == 1 ? "its conversation" : "their conversations")")
        }
        if contents.drafts > 0 { lines.append(count(contents.drafts, "draft")) }
        switch (contents.hasInstructions, contents.facts) {
        case (true, 0): lines.append("Its context")
        case (true, let facts): lines.append("Its context and \(count(facts, "fact"))")
        case (false, 0): break
        case (false, let facts): lines.append(count(facts, "fact"))
        }
        lines.append("What you turned on or off in it")
        if contents.routines > 0 { lines.append(count(contents.routines, "routine")) }
        if contents.apps > 0 { lines.append(count(contents.apps, "app")) }
        if contents.templates > 0 { lines.append(count(contents.templates, "template")) }
        if contents.hasOwnTools { lines.append("Its own skills and tools") }
        if contents.hasOwnConnections { lines.append("Its own connections, with their keys") }
        if contents.containers > 0 {
            lines.append(contents.containers == 1 ? "The container of its tasks" : "The containers of its tasks")
        }
        return lines
    }

    static func keptLines(_ contents: WorkspaceArchiveContents) -> [String] {
        let made = switch (contents.tasks > 0, contents.apps > 0) {
        case (true, true): ", with what its tasks and apps made"
        case (true, false): ", with what its tasks made"
        case (false, true): ", with what its apps made"
        case (false, false): ""
        }
        return [
            (contents.folders.isEmpty ? "Your files" : "The files in \(list(contents.folders))") + made,
            "Connections and keys for all workspaces"
        ]
    }

    // MARK: - When it was not saved

    static let notArchivedTitle = "Workspace not archived"
    static let notArchived = "ASTRA couldn't save the change, so the workspace was not archived."
    static let notRestoredTitle = "Workspace not restored"
    static let notRestored = "ASTRA couldn't save the change, so the workspace is still archived."
    static let notDeletedTitle = "Workspace not deleted"
    static let notDeleted = "ASTRA couldn't save the deletion, so the workspace was kept."

    // MARK: - Pages of an archived workspace

    static let overviewTasks = "What was done here"
    static let noTasks = "No tasks in this workspace"
    /// The verb of a card or a row that asks for an answer in a workspace in use.
    static let see = "See"
    static let unsavedContext = "You have changes here that are not saved. They come back when you restore the workspace."
    static let noInstructions = "This workspace has no instructions."
    static let draftDetail = "This is a draft. It was not started."

    // MARK: - Pieces

    static func count(_ count: Int, _ one: String) -> String {
        "\(count.formatted()) \(count == 1 ? one : one + "s")"
    }

    /// Nobody reads a longer list.
    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        case 2: "\(names[0]) and \(names[1])"
        case 3: "\(names[0]), \(names[1]) and \(names[2])"
        default: "\(names[0]), \(names[1]) and \((names.count - 2).formatted()) other folders"
        }
    }
}
