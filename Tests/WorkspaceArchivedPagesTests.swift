import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Everything in an archived workspace can be read, and no page offers to start
/// or change something.
@Suite("Archived workspace pages")
@MainActor
struct WorkspaceArchivedPagesTests {
    private let container: ModelContainer
    private let workspace: Workspace
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        container.mainContext.autosaveEnabled = false
        workspace = Workspace(name: "Study", primaryPath: "/tmp/example/study")
        container.mainContext.insert(workspace)
        workspace.archivedAt = now
    }

    private func task(_ title: String, _ status: TaskStatus = .completed, daysAgo: Double = 0) -> AgentTask {
        let task = AgentTask(title: title, goal: "Goal of \(title)", workspace: workspace)
        container.mainContext.insert(task)
        task.status = status
        task.updatedAt = now.addingTimeInterval(-daysAgo * 86_400)
        task.createdAt = task.updatedAt.addingTimeInterval(-3_600)
        task.completedAt = task.isTerminal ? task.updatedAt : nil
        return task
    }

    private func app(_ lifecycle: WorkspaceAppLifecycleStatus) -> WorkspaceApp {
        let app = WorkspaceApp(
            workspaceID: workspace.id, logicalID: "example", name: "Example",
            manifestRelativePath: ".astra/apps/example/manifest.json",
            appDirectoryRelativePath: ".astra/apps/example", manifestDigest: "digest"
        )
        app.lifecycleStatus = lifecycle
        return app
    }

    // MARK: The environment

    @Test("Only an archived workspace says that it is one, and only with workspace navigation")
    func scope() {
        func read(_ workspace: Workspace?, isOn: Bool = true) -> Bool? {
            let probe = Probe()
            let host = NSHostingView(rootView: ArchiveProbe(probe: probe)
                .modifier(WorkspaceArchiveScope(workspace: workspace, isOn: isOn)))
            let window = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 40, height: 40),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer {
                window.contentView = nil
                window.close()
            }
            host.layoutSubtreeIfNeeded()
            return probe.isArchived
        }
        #expect(read(workspace) == true)
        #expect(read(workspace, isOn: false) == false)
        #expect(read(nil) == false)
        #expect(read(Workspace(name: "Other", primaryPath: "/tmp/example/other")) == false)
    }

    // MARK: What the window shows

    @Test("Neither the composer of an app nor a draft app opens")
    func windowPresentation() {
        func presentation(
            app: WorkspaceApp? = nil, composesApp: Bool = false, isArchived: Bool = true
        ) -> ContentDetailPresentation {
            .resolve(
                selectedTask: nil, effectiveWorkspace: workspace, isComposingTask: false, selectedWorkspaceApp: app,
                isComposingWorkspaceApp: composesApp, usesWorkspaceSections: true, isArchived: isArchived
            )
        }
        #expect(presentation(composesApp: true, isArchived: false) == .workspaceAppStudio)
        #expect(presentation(composesApp: true) == .workspaceHome)
        #expect(presentation(app: app(.draft), isArchived: false) == .workspaceAppStudio)
        #expect(presentation(app: app(.draft)) == .workspaceHome)
        #expect(presentation(app: app(.published)) == .workspaceApp)
    }

    @Test("A window opens in a workspace in use, and in an archived one only when there is no other")
    func restoredWorkspace() {
        let other = Workspace(name: "Zulu", primaryPath: "/tmp/example/zulu")
        func restored(last: Workspace?, among workspaces: [Workspace]) -> Workspace? {
            ContentWorkspaceSelectionResolver.restoredWorkspace(
                workspaces: workspaces, currentSelection: nil,
                lastSelectedWorkspaceID: last?.id.uuidString ?? "", lastSelectedWorkspacePath: last?.primaryPath ?? ""
            )
        }
        #expect(restored(last: nil, among: [workspace, other]) === other)
        #expect(restored(last: workspace, among: [workspace, other]) === other)
        #expect(restored(last: workspace, among: [workspace]) === workspace)
    }

    // MARK: The header

    @Test("The header has no New task on any page, also not over an open task")
    func header() {
        var model = WorkspaceHeaderModel(workspaceID: workspace.id, workspaceName: workspace.name)
        model.isArchived = true
        for section in WorkspaceSection.allCases {
            model.selectedSection = section
            #expect(!model.showsNewTask, "\(section)")
        }
        model.openTask = WorkspaceHeaderTask(task: task("Summary"))
        #expect(!model.showsNewTask)
    }

    @Test("The state of a task is what it ended with, and asks for nothing", arguments: TaskStatus.allCases)
    func calmState(status: TaskStatus) {
        let state = WorkspaceHeaderTaskState.resolve(status: status, isDone: false)
        #expect(!state.asRecord.needsPerson)
        #expect(state.asRecord.title == state.title)
        #expect(state.asRecord.symbolName == state.symbolName)
    }

    // MARK: Overview

    @Test("The cards of the Overview invite to nothing and edit nothing")
    func overviewCards() {
        let empty = WorkspaceOverviewCards.cards(
            instructions: "", memoryCount: 0, capabilities: WorkspaceOverviewCapabilities(), folders: ["study"], apps: []
        )
        #expect(WorkspaceOverviewCards.forReading(empty).map(\.section) == [.files])

        let full = WorkspaceOverviewCards.forReading(WorkspaceOverviewCards.cards(
            instructions: "Use the example data.", memoryCount: 2,
            capabilities: WorkspaceOverviewCapabilities(names: ["GitHub"]), folders: ["study"], apps: ["Checklist"]
        ))
        #expect(full.map(\.section) == [.context, .capabilities, .files, .apps])
        #expect(full.map(\.verb) == ["See", "See all", "Open", "See all"])
        #expect(full.first?.lines == ["Use the example data."])
    }

    @Test("The latest tasks are in the order of their dates, with nothing that asks")
    func overviewTasks() {
        let tasks = [task("asks", .pendingUser, daysAgo: 9), task("finished", daysAgo: 1), task("failed", .failed, daysAgo: 3)]
        tasks[1].unreadAt = now
        let latest = WorkspaceOverviewLatestTasks(tasks: tasks, isArchived: true)
        #expect(latest.rows.map(\.title) == ["finished", "failed", "asks"])
        #expect(latest.rows.allSatisfy { !$0.state.needsPerson && !$0.isUnread })
        // The same tasks in use.
        #expect(WorkspaceOverviewLatestTasks(tasks: tasks).rows.first?.title == "asks")
    }

    // MARK: The board

    @Test("The board hides no old task, and puts none first")
    func board() {
        let tasks = [task("asks", .pendingUser, daysAgo: 60), task("old", daysAgo: 40), task("new", daysAgo: 1)]
        let content = KanbanPageContent(tasks: tasks, context: .init(now: now, isArchived: true))
        #expect(content[.review].tasks.map(\.title) == ["new", "old", "asks"])
        #expect(content[.review].older.isEmpty)
        #expect(content.waiting.isEmpty)

        let inUse = KanbanPageContent(tasks: tasks, context: .init(now: now))
        #expect(inUse[.review].tasks.first?.title == "asks")
        #expect(inUse.waiting.map(\.title) == ["asks"])
    }

    @Test("An empty board does not invite to a first task")
    func emptyBoard() {
        #expect(KanbanBoardPage.emptyText(for: .review, isBoardEmpty: true, isArchived: true) == "No tasks in this workspace")
        #expect(KanbanBoardPage.emptyText(for: .done, isBoardEmpty: true, isArchived: true) == "No closed tasks")
        #expect(KanbanBoardPage.emptyText(for: .review, isBoardEmpty: true) != "No tasks in this workspace")
    }

    // MARK: Apps, Capabilities and Routines

    @Test("The sentence of a list says what can be read, without an offer")
    func listSentences() {
        for copy in [WorkspaceSectionPageCopy.apps, .capabilities, .routines] {
            for isEmpty in [true, false] {
                let sentence = copy.detail(isEmpty: isEmpty, isArchived: true)
                #expect(sentence != copy.detail(isEmpty: isEmpty), "\(copy.title)")
                #expect(sentence.hasSuffix(".") && sentence.filter { $0 == "." }.count == 1, "\(sentence)")
                for offer in ["Add", "Turn on", "Build", "New", "Create"] {
                    #expect(!sentence.contains(offer), "\(sentence)")
                }
            }
        }
        #expect(WorkspaceCapabilityWords.pageDetail(isEmpty: true, isArchived: true)
            == WorkspaceSectionPageCopy.capabilities.archivedEmptyDetail)
        #expect(WorkspaceCapabilityWords.pageDetail(isEmpty: true, isArchived: false)
            == WorkspaceCapabilityWords.emptyDetail)
    }

    @Test("A finished app opens, and a draft of one does not")
    func appRows() {
        #expect(WorkspaceAppsPage.opens(app(.published), isArchived: true))
        #expect(!WorkspaceAppsPage.opens(app(.draft), isArchived: true))
        #expect(WorkspaceAppsPage.opens(app(.draft), isArchived: false))
    }

    @Test("The page of an app that needs its workspace gives way to what the app saved")
    func appPage() {
        var dataApp = WorkspaceAppManifest(
            app: WorkspaceAppManifestMetadata(id: "notes", name: "Notes"), html: "<main></main>"
        )
        dataApp.storage = WorkspaceAppStorageSchema(tables: [
            WorkspaceAppStorageTable(name: "notes", columns: [
                WorkspaceAppStorageColumn(name: "id", type: "uuid", primaryKey: true, required: true)
            ])
        ])
        dataApp.actions = [WorkspaceAppActionSpec(id: "query", type: "appStorage.query", table: "notes")]
        #expect(WorkspaceArchivedApp.hidesPage(of: dataApp, isArchived: true))
        #expect(!WorkspaceArchivedApp.hidesPage(of: dataApp, isArchived: false))

        // A page that asks for nothing works without its workspace.
        let plain = WorkspaceAppManifest(
            app: WorkspaceAppManifestMetadata(id: "converter", name: "Converter"), html: "<main></main>"
        )
        #expect(!WorkspaceArchivedApp.hidesPage(of: plain, isArchived: true))
        dataApp.html = nil
        #expect(!WorkspaceArchivedApp.hidesPage(of: dataApp, isArchived: true))
        #expect(!WorkspaceArchivedApp.hidesPage(of: nil, isArchived: true))
    }

    @Test("A saved row of an app can be neither edited nor deleted")
    func appRowActions() {
        let action = WorkspaceAppDetailActionPresentation(
            id: "update", label: "Update", type: "appStorage.update", isEnabled: true, disabledReason: nil,
            input: WorkspaceAppActionInput(table: "notes")
        )
        let actions = WorkspaceAppStorageRowActionsPresentation(
            tableName: "notes", primaryKey: "id", updateAction: action, deleteAction: action
        )
        #expect(actions.hasActions)
        #expect(!WorkspaceArchivedApp.rowActions(actions).hasActions)
        #expect(WorkspaceArchivedApp.rowActions(actions).tableName == "notes")
    }

    // MARK: A draft

    @Test("A draft shows its messages as they were saved")
    func draftConversation() {
        let draft = task("Draft", .draft)
        draft.draftMessages = #"[{"role":"user","content":"Plan the refresh"},{"role":"assistant","content":" "},"#
            + #"{"role":"assistant","content":"Here is a plan."}]"#
        #expect(WorkspaceArchivedDraftLine.lines(of: draft) == [
            .init(id: 0, isFromPerson: true, text: "Plan the refresh"),
            .init(id: 1, isFromPerson: false, text: "Here is a plan.")
        ])
    }

    @Test("A draft without a conversation shows its history, or what it should do")
    func draftWithoutConversation() {
        let draft = task("Draft", .draft)
        #expect(WorkspaceArchivedDraftLine.lines(of: draft).map(\.text) == ["Goal of Draft"])

        for (type, text, second) in [("agent.response", "Done.", 2.0), ("user.message", "Do it.", 1), ("tool.use", "{}", 3)] {
            let event = TaskEvent(task: draft, type: type, payload: text)
            event.timestamp = now.addingTimeInterval(second)
            container.mainContext.insert(event)
        }
        let lines = WorkspaceArchivedDraftLine.lines(of: draft)
        #expect(lines.map(\.text) == ["Do it.", "Done."])
        #expect(lines.map(\.isFromPerson) == [true, false])
    }
}

@MainActor
private final class Probe {
    var isArchived: Bool?
}

private struct ArchiveProbe: View {
    let probe: Probe
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        let _ = { probe.isArchived = isArchived }()
        Color.clear
    }
}
