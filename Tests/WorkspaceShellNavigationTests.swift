import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Where each intent lands, and what the row offers there.
@Suite("Workspace shell navigation")
@MainActor
struct WorkspaceShellNavigationTests {

    private func makeWorkspace(_ name: String = "Sample data") -> Workspace {
        Workspace(name: name, primaryPath: "/tmp/\(name)")
    }

    // MARK: Pages

    @Test("Overview and Tasks are one view, so a change between them keeps the text")
    func pageOfEachSection() {
        let pages = WorkspaceSection.allCases.map { WorkspaceShellPageKind($0) }
        #expect(pages == [.composer, .composer, .list, .files, .context, .list, .list])
    }

    @Test("Apps has a tab with an app, and while its page is open")
    func appsTab() {
        #expect(!WorkspaceSection.visible(hasApps: false, selected: .overview).contains(.apps))
        #expect(WorkspaceSection.visible(hasApps: false, selected: .apps) == WorkspaceSection.allCases)
        #expect(WorkspaceSection.visible(hasApps: true, selected: .overview) == WorkspaceSection.allCases)
    }

    // MARK: Landing

    @Test("A click on a workspace lands on Overview with the cursor in the composer, also on the open one")
    func openWorkspaceLandsOnOverview() {
        let model = SceneSelectionModel()
        let workspace = makeWorkspace()
        for _ in 0..<2 {
            model.openSection(.routines, in: workspace)
            let page = model.sectionRequest
            let cursor = model.composerFocusRequest
            model.openWorkspace(workspace)
            #expect(model.workspaceSection == .overview)
            #expect(model.sectionRequest == page + 1)
            #expect(model.composerFocusRequest == cursor + 1)
        }
    }

    @Test("A link to a workspace lands on Overview, and a change in the list leaves the page alone")
    func linkLandsOnOverview() {
        let model = SceneSelectionModel()
        let workspace = makeWorkspace()
        model.openSection(.files, in: workspace)
        let page = model.sectionRequest

        func update(_ policy: ContentWorkspaceSelectionUpdate.WorkspaceAppSurfacePolicy) -> ContentWorkspaceSelectionUpdate {
            ContentWorkspaceSelectionUpdate(
                selectedTask: nil, selectedWorkspace: workspace, isComposingTask: false,
                workspaceAppSurfacePolicy: policy
            )
        }
        _ = model.apply(update(.preserveIfWorkspaceMatches))
        #expect(model.workspaceSection == .files)
        #expect(model.sectionRequest == page)

        _ = model.apply(update(.clear))
        #expect(model.workspaceSection == .overview)
        #expect(model.sectionRequest == page + 1)
    }

    @Test("A link to a task opens it over the board")
    func linkToTask() {
        let model = SceneSelectionModel()
        let workspace = makeWorkspace()
        let task = AgentTask(title: "Report", goal: "Report", workspace: workspace)
        model.openWorkspace(makeWorkspace("Other"))
        _ = model.apply(ContentWorkspaceSelectionCoordinator(
            selectedTask: nil, selectedWorkspace: model.selectedWorkspace, isComposingTask: false
        ).open(task: task))
        #expect(model.selectedTask === task)
        #expect(model.selectedWorkspace === workspace)
        #expect(model.workspaceSection == .tasks)
    }

    @Test("A workspace made while a task is open starts on Overview")
    func newWorkspaceWithAnOpenTask() {
        let workspace = makeWorkspace()
        let task = AgentTask(title: "Example task", goal: "example", workspace: workspace)
        let model = SceneSelectionModel()
        model.openTask(task)
        #expect(model.workspaceSection == .tasks)

        // The window hands the open task on, and lets go of it one step later.
        let created = makeWorkspace("Created")
        _ = model.apply(ContentWorkspaceSelectionCoordinator(
            selectedTask: task, selectedWorkspace: workspace, isComposingTask: false
        ).create(workspace: created))
        #expect(model.selectedWorkspace === created)
        #expect(model.workspaceSection == .overview)
    }

    @Test("The builder of an app belongs to Apps")
    func appStudioSelectsApps() {
        let model = SceneSelectionModel()
        model.openWorkspace(makeWorkspace())
        model.composeApp()
        #expect(model.workspaceSection == .apps)
    }

    @Test("A page takes the cursor only on the visit that asked for it")
    func cursorOnRequest() {
        let model = SceneSelectionModel()
        let workspace = makeWorkspace()
        model.openSection(.context, in: workspace, startsWithCursor: true)
        #expect(model.sectionStartsWithCursor)
        model.openSection(.tasks)
        #expect(!model.sectionStartsWithCursor)
        model.openSection(.context)
        #expect(!model.sectionStartsWithCursor)

        model.openSection(.context, startsWithCursor: true)
        model.openWorkspace(workspace)
        model.openSection(.context)
        #expect(!model.sectionStartsWithCursor)
    }

    // MARK: Details

    @Test("Details need a task, and what the person chose stays")
    func detailsNeedTask() {
        let model = RightPanelPresentationModel(defaults: InMemoryDefaults())
        model.setDetailsShown(true)
        #expect(!model.showsDetails(hasOpenTask: false))
        #expect(!model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: nil))
        #expect(model.showsDetails(hasOpenTask: true))
        #expect(model.isDetailsShown)
    }

    @Test("Details comes back after a launch as the person left it, and not because the old rail was open")
    func detailsAfterLaunch() {
        let defaults = InMemoryDefaults(["isWorkspaceRightRailVisible": true])
        let first = RightPanelPresentationModel(defaults: defaults)
        #expect(!first.isDetailsShown)
        first.setDetailsShown(true)
        #expect(RightPanelPresentationModel(defaults: defaults).isDetailsShown)
        first.setDetailsShown(false)
        #expect(!RightPanelPresentationModel(defaults: defaults).isDetailsShown)
    }

    @Test("Closed details stay closed with a task, and a shelf counts without one")
    func detailsClosed() {
        let owner = ShelfFilesOwner.ephemeral(UUID())
        let model = RightPanelPresentationModel(defaults: InMemoryDefaults())
        #expect(!model.showsDetails(hasOpenTask: true))
        model.openShelfTab(.start, in: owner)
        #expect(model.hasAnyPanelPresented(hasWorkspace: true, hasOpenTask: false, shelfOwner: owner))
    }

    @Test("A shelf leaves the choice for Details")
    func shelfAndDetails() {
        let model = RightPanelPresentationModel(defaults: InMemoryDefaults())
        model.setDetailsShown(true)
        model.openShelfTab(.start, in: .ephemeral(UUID()))
        #expect(model.isDetailsShown)
    }

    // MARK: The menu of a task

    private static let menus: [(TaskStatus, [WorkspaceShellTaskMenu.Item])] = [
        (.draft, [.rename, .pin, .close]),
        (.queued, [.rename, .pin, .close, .runNow]),
        (.running, [.rename, .pin, .cancel]),
        (.pendingUser, [.rename, .pin, .close]),
        (.completed, [.rename, .pin, .close]),
        (.failed, [.rename, .pin, .close, .retry]),
        (.cancelled, [.rename, .pin, .close, .retry]),
        (.budgetExceeded, [.rename, .pin, .close, .retry]),
    ]

    @Test("The menu offers what fits the state of the task", arguments: TaskStatus.allCases)
    func menuItems(status: TaskStatus) throws {
        let expected = try #require(Self.menus.first { $0.0 == status }?.1)
        #expect(WorkspaceShellTaskMenu.items(status: status, isDone: false, isPinned: false, activity: nil) == expected)
    }

    @Test("The shell's ends of the menu bring their lines, so the page's own items never start with one")
    func menuLines() {
        func height(_ menu: WorkspaceShellTaskMenu?) -> CGFloat {
            NSHostingView(rootView: VStack(spacing: 0) {
                WorkspaceShellTaskMenuItems(place: .first)
                WorkspaceShellTaskMenuItems(place: .last)
            }.environment(\.workspaceShellTaskMenu, menu)).fittingSize.height
        }
        let line = NSHostingView(rootView: MenuDivider()).fittingSize.height
        let task = WorkspaceShellTaskMenu(items: [.rename, .pin]) { _ in }
        let conversation = WorkspaceShellTaskMenu(items: [.rename, .pin], isForConversation: true) { _ in }
        // An archived workspace: only the page's own items.
        #expect(height(nil) == 0)
        // The page's own items go between two lines; a conversation has none.
        #expect(line > 0)
        #expect(height(task) == height(conversation) + line)
    }

    @Test("What the page of the task has a button for is not in its menu too")
    func menuLeavesOut() {
        func height(_ items: [WorkspaceShellTaskMenu.Item], leavingOut: Set<WorkspaceShellTaskMenu.Item> = []) -> CGFloat {
            NSHostingView(rootView: VStack(spacing: 0) {
                WorkspaceShellTaskMenuItems(place: .first, leavingOut: leavingOut)
            }.environment(\.workspaceShellTaskMenu, WorkspaceShellTaskMenu(items: items) { _ in })).fittingSize.height
        }
        #expect(height([.rename, .pin, .close], leavingOut: [.close, .reopen]) == height([.rename, .pin]))
        #expect(height([.rename, .pin, .close]) > height([.rename, .pin]))
    }

    @Test("The row of the open workspace starts a task, unless it is narrow or in the archive")
    func rowButtons() {
        func buttons(isSelected: Bool = true, isNarrow: Bool = false, isArchived: Bool = false) -> [WorkspaceBarRow.RowButton] {
            WorkspaceBarRow.buttons(isSelected: isSelected, isNarrow: isNarrow, isArchived: isArchived)
        }
        #expect(buttons() == [.newTask, .options])
        #expect(buttons(isArchived: true) == [.options])
        #expect(buttons(isNarrow: true).isEmpty)
        #expect(buttons(isSelected: false).isEmpty)
    }

    @Test("A closed task can be opened again, and a pinned one can be unpinned")
    func menuOfClosedTask() {
        #expect(WorkspaceShellTaskMenu.items(status: .completed, isDone: true, isPinned: true, activity: nil)
            == [.rename, .unpin, .reopen])
        #expect(WorkspaceShellTaskMenu.items(
            status: .completed, isDone: false, isPinned: false, activity: nil, canRename: false
        ) == [.pin, .close])
    }

    @Test("The menu closes and opens every task that does not run", arguments: TaskStatus.allCases)
    func menuClosesAndReopens(status: TaskStatus) {
        func items(isDone: Bool) -> [WorkspaceShellTaskMenu.Item] {
            WorkspaceShellTaskMenu.items(
                status: status, isDone: isDone, isPinned: false, activity: nil
            )
        }
        #expect(items(isDone: false).contains(.close) == (status != .running))
        #expect(!items(isDone: false).contains(.reopen))
        #expect(items(isDone: true).contains(.reopen) == (status != .running))
        #expect(!items(isDone: true).contains(.close))
    }

    @Test("A message that waits can be withdrawn, and the task is not run again beside it")
    func menuWithQueuedMessage() {
        let task = AgentTask(title: "Report", goal: "Report")
        let request = TaskTurnRequest(task: task, messageEventID: UUID(), sequence: 1, pluginDefinitions: [])
        let activity = TaskActivityPresentation(taskID: task.id, kind: .waitingForWorker, request: request.snapshot)
        let items = WorkspaceShellTaskMenu.items(status: .failed, isDone: false, isPinned: false, activity: activity)
        #expect(items.contains(.cancelQueuedMessage))
        #expect(!items.contains(.retry))
    }

    // MARK: One click, one answer

    @Test("The click that closed a list does not open it again, and the next one does")
    func secondClickCloses() {
        var clicks = WorkspaceHeaderPanelClicks()
        func hasClosed(_ panel: WorkspaceHeaderPanel) -> Bool { clicks.hasClosed(panel) }
        clicks.pressed(at: 10)
        #expect(!hasClosed(.tasks))

        // AppKit closes the list on the press, before or after the row sees it.
        clicks.pressed(at: 20)
        clicks.closedByItself(.tasks, at: 20.01)
        #expect(hasClosed(.tasks))
        clicks.pressed(at: 30)
        #expect(!hasClosed(.tasks))

        // Closed by a click somewhere else, then opened from its name.
        clicks.closedByItself(.tasks, at: 40)
        clicks.pressed(at: 41)
        #expect(!hasClosed(.tasks))

        // Closed by a click on the other name, which opens its own list.
        clicks.pressed(at: 50)
        clicks.closedByItself(.tasks, at: 50.01)
        #expect(!hasClosed(.sections))
    }

    @Test("Beside a page with a draft, Command-S goes to the shelf only while the keyboard is in it")
    func saveKeyFollowsTheKeyboard() {
        let shelf = CGRect(x: 800, y: 0, width: 400, height: 700)
        func target(_ focus: CGRect?) -> WorkspaceShellSaveTarget {
            .resolve(focus: focus, shelf: shelf, coversPage: false, pageHasDraft: true)
        }
        #expect(target(nil) == .page)
        #expect(target(.null) == .page)
        #expect(target(CGRect(x: 300, y: 100, width: 400, height: 300)) == .page)
        #expect(target(CGRect(x: 810, y: 40, width: 380, height: 600)) == .shelf)
        // The window itself has the keyboard when nothing in it does.
        #expect(target(CGRect(x: 0, y: 0, width: 1_200, height: 700)) == .page)
    }

    @Test("Command-S goes to the shelf when it covers the page, or when the page has nothing to save")
    func saveKeyWithoutThePage() {
        let shelf = CGRect(x: 800, y: 0, width: 400, height: 700)
        let page = CGRect(x: 300, y: 100, width: 400, height: 300)
        for focus in [nil, page] {
            #expect(WorkspaceShellSaveTarget.resolve(focus: focus, shelf: shelf, coversPage: true, pageHasDraft: true) == .shelf)
            #expect(WorkspaceShellSaveTarget.resolve(focus: focus, shelf: shelf, coversPage: false, pageHasDraft: false) == .shelf)
        }
    }

    @Test("⌘S on the page saves changed instructions, and otherwise the open fact")
    func saveKeyOnThePage() throws {
        let workspace = Workspace(name: "Example", primaryPath: "")
        workspace.instructions = "Saved text"
        workspace.memories = ["First fact"]
        try Self.context().insert(workspace)
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        var saves = 0
        let saver = WorkspaceContextSaver(workspace: workspace) { _ in saves += 1 }

        // Nothing to save.
        #expect(!draft.hasWorkForSaveKey)
        saver.saveForKey(draft)
        #expect(saves == 0)

        draft.openFact(WorkspaceContextFactEdit(opening: workspace.memories[0], at: 0))
        draft.editFact("First fact, longer")
        draft.edit("New text")
        saver.saveForKey(draft)
        #expect(saves == 1)
        #expect(workspace.instructions == "New text")
        #expect(workspace.memories == ["First fact"])
        #expect(draft.fact != nil)
        #expect(draft.hasWorkForSaveKey)

        saver.saveForKey(draft)
        #expect(saves == 2)
        #expect(workspace.memories == ["First fact, longer"])
        #expect(draft.fact == nil)
        #expect(!draft.hasWorkForSaveKey)

        // An empty fact cannot be saved. It stays open.
        draft.openFact(WorkspaceContextFactEdit(opening: workspace.memories[0], at: 0))
        draft.editFact("  ")
        saver.saveForKey(draft)
        #expect(saves == 2)
        #expect(workspace.memories == ["First fact, longer"])
        #expect(draft.fact != nil)
    }

    @Test("⌘S leaves the text that waits in an archived workspace")
    func saveKeyInAnArchivedWorkspace() throws {
        let workspace = Workspace(name: "Example", primaryPath: "")
        workspace.instructions = "Saved text"
        try Self.context().insert(workspace)
        let drafts = WorkspaceContextDraftStore()
        drafts.draft(for: workspace).edit("New text")
        #expect(WorkspaceShellSaveKey.draft(of: workspace, in: drafts)?.hasWorkForSaveKey == true)
        workspace.archivedAt = Date()
        #expect(WorkspaceShellSaveKey.draft(of: workspace, in: drafts) == nil)
        workspace.archivedAt = nil
        #expect(WorkspaceShellSaveKey.draft(of: workspace, in: drafts)?.hasWorkForSaveKey == true)
    }

    // MARK: The capabilities of the header

    @Test("Loaded capabilities belong to one workspace and to what is on in it")
    func loadedCapabilities() throws {
        let context = try Self.context()
        let reports = Workspace(name: "Example reports", primaryPath: "")
        let site = Workspace(name: "Example site", primaryPath: "")
        context.insert(reports)
        context.insert(site)
        let loaded = WorkspaceShellCapabilityRows()
        #expect(loaded[reports] == nil)
        #expect(!loaded.isCurrent(for: reports))

        loaded[reports] = []
        #expect(loaded[reports] == [])
        #expect(loaded.isCurrent(for: reports))
        #expect(loaded[site] == nil)
        #expect(!loaded.isCurrent(for: site))

        // They stay on screen until the new ones are there.
        reports.enabledPackIDs = ["example-pack"]
        #expect(!loaded.isCurrent(for: reports))
        #expect(loaded[reports] == [])

        loaded[reports] = nil
        #expect(loaded[reports] == nil)
    }

    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private static func context() throws -> ModelContext {
        let container = try ModelContainer(
            for: ASTRASchema.current, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        retained.append(container)
        return container.mainContext
    }
}
