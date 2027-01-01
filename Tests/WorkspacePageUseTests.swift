import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("The task of a page")
@MainActor
struct WorkspacePageUseTests {
    /// The context is enough for a test, and its models need the container.
    private static var retained: [ModelContainer] = []

    private func makeContainer() throws -> ModelContainer {
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        container.mainContext.autosaveEnabled = false
        Self.retained.append(container)
        return container
    }

    @Test("The task is found by its row, and a deleted one is not")
    func task() throws {
        let container = try makeContainer(), context = container.mainContext
        let workspace = Workspace(name: "Site", primaryPath: "/example")
        context.insert(workspace)
        let task = AgentTask(title: "Example", goal: "Example", workspace: workspace)
        context.insert(task)
        try context.save()
        let owner = ShelfBrowserOwner(task)

        #expect(WorkspacePageUse.task(owner, in: context) === task)
        // A window with a context that has not seen the task yet.
        #expect(WorkspacePageUse.task(owner, in: ModelContext(container))?.id == owner.taskID)
        #expect(WorkspacePageUse.task(ShelfBrowserOwner(taskID: owner.taskID), in: context) == nil)

        context.delete(task)
        try context.save()
        #expect(WorkspacePageUse.task(owner, in: context) == nil)
    }

    @Test("A private page has no task")
    func privatePage() throws {
        let context = try makeContainer().mainContext
        let page = ShelfBrowserSession(registry: ShelfBrowserBridgeRegistry(), pageProfiles: BrowserPageProfiles())
        defer { page.teardown() }
        #expect(WorkspacePageUse(of: page, openTask: nil, in: context, taskPages: TaskPages()) == nil)
    }

    @Test("ASTRA asks about a page only while a task is busy with it, with the name of another task")
    func inUse() {
        for state in [TaskPageState.working, .paused, .signIn] {
            #expect(WorkspacePageUse(state: state, isOwn: true).isInUse)
        }
        #expect(!WorkspacePageUse(state: .idle, isOwn: true).isInUse)
        #expect(WorkspacePageUse(state: .working, isOwn: true, taskTitle: "Site report").otherTask == nil)
        #expect(WorkspacePageUse(state: .working, isOwn: false, taskTitle: "Site report").otherTask == "Site report")
    }

    @Test("The question before a page closes says what happens to the task")
    func closingWords() {
        #expect(TaskPageWords.closingTitle(nil, isRunning: true) == "This task is using this page")
        #expect(TaskPageWords.closingTitle("Site report", isRunning: false) == "“Site report” waits at this page")
        #expect(TaskPageWords.closingDetail(isRunning: true) == "If you close it, the task continues without it.")
        // Without a run nothing goes on by itself.
        #expect(!TaskPageWords.closingDetail(isRunning: false).contains("continues"))
        #expect(!TaskPageWords.closeHelp(isRunning: false).contains("continues"))
    }

    @Test("A window with a page in use asks before it closes, and only then")
    func closingWindow() {
        #expect(WorkspaceWindowCloseQuestion.mayClosePages(0, ask: { _ in Issue.record("Nothing to ask"); return false }))
        var asked: [Int] = []
        #expect(!WorkspaceWindowCloseQuestion.mayClosePages(2, ask: { asked.append($0); return false }))
        #expect(WorkspaceWindowCloseQuestion.mayClosePages(1, ask: { asked.append($0); return true }))
        #expect(asked == [2, 1])
        #expect(TaskPageWords.closingWindowTitle(1) == "A task needs a page in this window")
        #expect(TaskPageWords.closingWindowTitle(3) == "Tasks need 3 pages in this window")
    }

    /// WebKit hands on the command when the web page has no use for the key, and
    /// a window gives it to the button that stops the open task.
    @Test("Esc in a page stays in the page")
    func escape() {
        final class Outside: NSView {
            var cancelled = 0
            override func cancelOperation(_ sender: Any?) { cancelled += 1 }
        }
        let outside = Outside(), page = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 30))
        outside.addSubview(page)
        page.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(outside.cancelled == 1)

        let box = WorkspacePageBox(page)
        outside.addSubview(box)
        #expect(page.superview === box && page.frame == box.bounds)
        box.setFrameSize(NSSize(width: 80, height: 60))
        #expect(page.frame == box.bounds)
        page.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(outside.cancelled == 1)

        // The same for the text of a document and of a query.
        let text = ShelfDocumentTextView(frame: page.frame)
        outside.addSubview(text)
        text.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(outside.cancelled == 1)
    }

    @Test("A key of the page does nothing while the shelf has the whole window")
    func keyUnderTheShelf() throws {
        var sent = 0
        func page(isCovered: Bool) -> some View {
            Button("Send") { sent += 1 }
                .pageShortcut(.return)
                .environment(\.isCoveredByShelf, isCovered)
                .frame(width: 200, height: 100)
        }
        let host = NSHostingView(rootView: page(isCovered: false))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        host.layoutSubtreeIfNeeded()
        #expect(window.performKeyEquivalent(with: key))
        #expect(sent == 1)

        host.rootView = page(isCovered: true)
        host.layoutSubtreeIfNeeded()
        #expect(!window.performKeyEquivalent(with: key))
        #expect(sent == 1)

        host.rootView = page(isCovered: false)
        host.layoutSubtreeIfNeeded()
        #expect(window.performKeyEquivalent(with: key))
        #expect(sent == 2)
    }

    @Test("A shelf that has no room is no page for the composer")
    func context() {
        let store = WorkspacePageStore()
        let page = ShelfBrowserSession(registry: ShelfBrowserBridgeRegistry(), pageProfiles: BrowserPageProfiles())
        defer { page.teardown() }
        let owner = ShelfFilesOwner.ephemeral(UUID())
        let context = WorkspacePageContext(store: store, owner: owner, shownPage: page, show: { _ in })
        #expect(context.withoutShownPage.shownPage == nil)
        #expect(context.withoutShownPage.owner == owner)
        #expect(context.withoutShownPage.store === store)
    }
}
