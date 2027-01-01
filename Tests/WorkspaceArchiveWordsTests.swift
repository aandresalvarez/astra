import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The two questions name what happens. A line that is not true, or says that
/// there are zero of something, does not belong there.
@Suite("Workspace archive words")
@MainActor
struct WorkspaceArchiveWordsTests {
    // MARK: Before archiving

    @Test("What stops, one of each and more")
    func whatStops() {
        func first(_ running: Int, _ waiting: Int) -> String? {
            WorkspaceArchiveWords.whileArchivedLines(
                work: WorkspaceArchiveWork(runningTasks: running, waitingTasks: waiting), tasks: 0
            ).first
        }
        #expect(first(1, 0) == "1 running task stops.")
        #expect(first(2, 0) == "2 running tasks stop.")
        #expect(first(0, 1) == "1 waiting task stops.")
        #expect(first(1, 1) == "1 running task and 1 waiting task stop.")
        #expect(first(3, 2) == "3 running tasks and 2 waiting tasks stop.")
    }

    @Test("Routines and tasks have a line only when there are any")
    func routinesAndTasks() {
        #expect(WorkspaceArchiveWords.whileArchivedLines(work: WorkspaceArchiveWork(routines: 1), tasks: 1) == [
            "Its routine does not run.", "You can still read and find its task.", "Its files stay where they are."
        ])
        #expect(WorkspaceArchiveWords.whileArchivedLines(work: WorkspaceArchiveWork(routines: 3), tasks: 12) == [
            "Its 3 routines do not run.", "You can still read and find its 12 tasks.", "Its files stay where they are."
        ])
        #expect(WorkspaceArchiveWords.whileArchivedLines(work: WorkspaceArchiveWork(), tasks: 0)
            == ["Its files stay where they are."])
    }

    // MARK: Before deleting

    @Test("An empty workspace has a short list, without a single zero")
    func nothingInside() {
        let empty = WorkspaceArchiveContents()
        #expect(WorkspaceArchiveWords.deletedLines(empty) == ["What you turned on or off in it"])
        #expect(WorkspaceArchiveWords.keptLines(empty) == ["Your files", "Connections and keys for all workspaces"])
    }

    @Test("One of each")
    func oneOfEach() {
        let contents = WorkspaceArchiveContents(
            tasks: 1, drafts: 1, hasInstructions: true, facts: 1, routines: 1, apps: 1, templates: 1,
            hasOwnTools: true, hasOwnConnections: true, containers: 1, folders: ["study"]
        )
        #expect(WorkspaceArchiveWords.deletedLines(contents) == [
            "1 task, with its conversation", "1 draft", "Its context and 1 fact", "What you turned on or off in it",
            "1 routine", "1 app", "1 template", "Its own skills and tools", "Its own connections, with their keys",
            "The container of its tasks"
        ])
        #expect(WorkspaceArchiveWords.keptLines(contents).first
            == "The files in study, with what its tasks and apps made")
    }

    @Test("Many of each")
    func manyOfEach() {
        let contents = WorkspaceArchiveContents(tasks: 12, drafts: 2, facts: 4, routines: 3, apps: 2, templates: 5, containers: 2)
        #expect(WorkspaceArchiveWords.deletedLines(contents) == [
            "12 tasks, with their conversations", "2 drafts", "4 facts", "What you turned on or off in it",
            "3 routines", "2 apps", "5 templates", "The containers of its tasks"
        ])
    }

    @Test("Folders are named, and a long list ends in a number", arguments: [
        (["study"], "The files in study"),
        (["study", "data"], "The files in study and data"),
        (["study", "data", "docs"], "The files in study, data and docs"),
        (["study", "data", "docs", "code"], "The files in study, data and 2 other folders")
    ])
    func folders(names: [String], line: String) {
        #expect(WorkspaceArchiveWords.keptLines(WorkspaceArchiveContents(folders: names)).first == line)
    }

    // MARK: What is counted

    @Test("The numbers are those of this workspace, and a draft is no task")
    func contents() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = container.mainContext
        let workspace = Workspace(name: "Study", primaryPath: "/tmp/example/study", additionalPaths: ["/tmp/example/data"])
        let other = Workspace(name: "Other", primaryPath: "/tmp/example/other")
        [workspace, other].forEach(context.insert)
        workspace.instructions = " \n"
        for (title, status, owner) in [
            ("Finished", TaskStatus.completed, workspace), ("Asks", .pendingUser, workspace),
            ("Begun", .draft, workspace), ("Elsewhere", .completed, other)
        ] {
            let task = AgentTask(title: title, goal: title, workspace: owner)
            task.status = status
            context.insert(task)
        }
        context.insert(TaskSchedule(
            name: "Weekly", goal: "Weekly", workspace: workspace, scheduleType: .interval, nextFireDate: Date()
        ))
        for owner in [workspace, other] {
            context.insert(WorkspaceApp(
                workspaceID: owner.id, logicalID: "example", name: "Example",
                manifestRelativePath: ".astra/apps/example/manifest.json",
                appDirectoryRelativePath: ".astra/apps/example", manifestDigest: "digest"
            ))
        }
        try context.save()

        #expect(WorkspaceArchiveContents(of: workspace, in: context) == WorkspaceArchiveContents(
            tasks: 2, drafts: 1, routines: 1, apps: 1, folders: ["study", "data"]
        ))
        workspace.instructions = "Use the example data."
        #expect(WorkspaceArchiveContents(of: workspace, in: context).hasInstructions)
        #expect(WorkspaceArchiveContents(of: other, in: context) == WorkspaceArchiveContents(
            tasks: 1, apps: 1, folders: ["other"]
        ))
    }
}
