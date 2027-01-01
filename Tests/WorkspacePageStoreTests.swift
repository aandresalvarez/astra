import Combine
import Foundation
import Testing
@testable import ASTRA

@Suite("The pages of a workspace")
@MainActor
struct WorkspacePageStoreTests {
    private let reports = ShelfFilesOwner.ephemeral(UUID())
    private let site = ShelfFilesOwner.ephemeral(UUID())
    private let task = ShelfBrowserOwner(taskID: UUID())
    private let otherTask = ShelfBrowserOwner(taskID: UUID())

    private func address(_ text: String) throws -> URL { try #require(URL(string: text)) }

    // MARK: Opening

    @Test("The same address is one page, and another address is another one")
    func addresses() throws {
        let window = Window()
        defer { window.close() }
        let first = window.store.page(showing: try address("https://example.org/a"), in: reports, source: "test")
        #expect(window.loads == ["https://example.org/a"])
        let again = window.store.page(showing: try address("HTTPS://Example.org/a"), in: reports, source: "test")
        #expect(again === first)
        #expect(window.loads.count == 1)

        let second = window.store.page(showing: try address("https://example.org/b"), in: reports, source: "test")
        #expect(second !== first)
        #expect(window.store.pages(of: reports).count == 2)

        // Each workspace has pages of its own.
        let elsewhere = window.store.page(showing: try address("https://example.org/a"), in: site, source: "test")
        #expect(elsewhere !== first)
        #expect(window.store.workspace(of: elsewhere.bridgeSessionID) == site)
        #expect(window.store.workspace(of: first.bridgeSessionID) == reports)
    }

    @Test("A file that is open is read again, because it can have changed")
    func files() throws {
        let window = Window()
        defer { window.close() }
        let file = URL(fileURLWithPath: "/example/report.html")
        let page = window.store.page(showing: file, in: reports, source: "test")
        #expect(window.store.page(showing: file, in: reports, source: "test") === page)
        #expect(window.loads == [file.absoluteString, file.absoluteString])
        // Not under the hands of a task.
        window.inUse = [page.bridgeSessionID]
        #expect(window.store.page(showing: file, in: reports, source: "test") === page)
        #expect(window.loads.count == 2)
        let other = window.store.page(showing: URL(fileURLWithPath: "/example/other.html"), in: reports, source: "test")
        #expect(other !== page)
    }

    @Test("One empty page is enough, except when a task has it")
    func emptyPages() {
        let window = Window()
        defer { window.close() }
        let page = window.store.emptyPage(in: reports)
        #expect(window.store.isEmpty(page))
        #expect(window.store.emptyPage(in: reports) === page)
        window.owners[page.bridgeSessionID] = task
        let next = window.store.emptyPage(in: reports)
        #expect(next !== page)

        window.store.names.expect("https://example.org", in: next.bridgeSessionID)
        #expect(!window.store.isEmpty(next))
        #expect(window.store.emptyPage(in: reports) !== next)
    }

    @Test("A link that opens a window gets a tab beside its page")
    func openedByLink() throws {
        let window = Window()
        defer { window.close() }
        let opener = window.open(in: reports)
        window.panel.openShelfTab(.files, in: reports)
        window.panel.selectShelfTab(.page(opener.bridgeSessionID), in: reports)

        let opened = try #require(opener.openPage?())
        #expect(window.store.pages(of: reports).contains { $0 === opened })
        #expect(window.tabs(of: reports) == [.page(opener.bridgeSessionID), .page(opened.bridgeSessionID), .files])
        #expect(window.panel.shelf(of: reports).selected == .page(opened.bridgeSessionID))
        #expect(window.owners.isEmpty)
    }

    @Test("Without tabs a link opens in its own page")
    func openedWithoutTabs() {
        let window = Window()
        defer { window.close() }
        let opener = window.open(in: reports)
        window.store.tabs = nil
        #expect(opener.openPage?() == nil)
        #expect(window.store.pages(of: reports).count == 1)
    }

    // MARK: Closing

    @Test("A page that closes itself takes its tab with it, and says so")
    func closesItself() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports), other = window.open(in: reports)
        var said = 0
        let listening = window.store.didCloseByItself.sink { said += 1 }
        defer { listening.cancel() }
        page.closePage?()
        #expect(window.tabs(of: reports) == [.page(other.bridgeSessionID)])
        #expect(window.store.page(page.bridgeSessionID) == nil)
        #expect(said == 1)
        #expect(page.closePage == nil)
    }

    @Test("A page that closes leaves its task and every list")
    func closing() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports), other = window.open(in: reports)
        let id = page.bridgeSessionID
        window.owners[id] = task
        window.store.pageAppeared(page)
        window.store.names.expect("https://example.org", in: id)
        window.store.close([id])
        #expect(window.owners.isEmpty)
        #expect(window.store.page(id) == nil)
        #expect(window.store.pageOnScreen == nil)
        #expect(window.store.names[id] == .init())
        #expect(window.store.pages(of: reports).map(\.bridgeSessionID) == [other.bridgeSessionID])
        // Again, for a tab and a page that both close.
        window.store.close([id])
        #expect(window.taken == [id])
    }

    @Test("An archived or deleted workspace closes its pages, and no others")
    func closingWorkspace() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports), kept = window.open(in: site)
        window.owners[page.bridgeSessionID] = task
        window.owners[kept.bridgeSessionID] = otherTask
        window.store.setDraft(window.open(in: reports), of: reports)
        // The same workspace in another window, which did not ask for this.
        let other = Window()
        defer { other.close() }
        let elsewhere = other.open(in: reports)
        other.panel.openShelfTab(.files, in: reports)
        other.panel.selectShelfTab(.page(elsewhere.bridgeSessionID), in: reports)
        var said = 0
        let listening = other.store.didCloseByItself.sink { said += 1 }
        defer { listening.cancel() }

        WorkspacePageStore.closeAll(of: reports)
        #expect(other.store.pages(of: reports).isEmpty)
        #expect(other.tabs(of: reports) == [.files] && said == 1)
        #expect(window.tabs(of: reports).isEmpty && window.tabs(of: site) == [.page(kept.bridgeSessionID)])
        #expect(window.store.pages(of: reports).isEmpty)
        #expect(window.store.draft(of: reports) == nil)
        #expect(window.store.page(kept.bridgeSessionID) === kept)
        #expect(window.owners == [kept.bridgeSessionID: otherTask])
    }

    @Test("A window that closes takes its pages with it, and knows which ones are in use")
    func closingWindow() {
        let window = Window(), other = Window()
        defer { window.close(); other.close() }
        let first = window.open(in: reports), second = window.open(in: site)
        let elsewhere = other.open(in: reports)
        window.owners = [first.bridgeSessionID: task, second.bridgeSessionID: otherTask]
        #expect(window.store.pagesInUse == 0)
        window.inUse = [first.bridgeSessionID, second.bridgeSessionID]
        #expect(window.store.pagesInUse == 2)

        window.store.closeAll()
        #expect(window.store.pages(of: reports).isEmpty && window.store.pages(of: site).isEmpty)
        #expect(window.owners.isEmpty && window.store.pagesInUse == 0)
        #expect(other.store.pages(of: reports).map(\.bridgeSessionID) == [elsewhere.bridgeSessionID])
    }

    @Test("A page in another window is shown there")
    func otherWindow() {
        let window = Window(), other = Window()
        defer { window.close(); other.close() }
        window.open(in: reports)
        let page = other.open(in: reports)
        other.panel.openShelfTab(.files, in: reports)
        other.panel.hideShelf(of: reports)
        let before = window.panel.shelf(of: reports)
        var asked: [ShelfFilesOwner] = []
        let listening = [
            other.store.isAskedFor.sink { asked.append($0) },
            window.store.isAskedFor.sink { _ in Issue.record("Not the page of this window") }
        ]
        defer { listening.forEach { $0.cancel() } }
        WorkspacePageStore.showInItsWindow(page.bridgeSessionID)
        #expect(asked == [reports])
        #expect(other.panel.shelf(of: reports).selected == .page(page.bridgeSessionID))
        #expect(other.panel.shelf(of: reports).isOpen)
        #expect(window.panel.shelf(of: reports) == before)
        // It closed meanwhile.
        WorkspacePageStore.showInItsWindow(UUID())
    }

    @Test("With today's navigation no task keeps a page, and the pages stay")
    func otherNavigation() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports)
        window.open(in: site)
        window.owners[page.bridgeSessionID] = task
        window.store.makeAllPrivate()
        #expect(window.owners.isEmpty)
        #expect(window.taken == [page.bridgeSessionID])
        #expect(window.store.page(page.bridgeSessionID) === page)
    }

    // MARK: The page of the next new task

    @Test("The draft page goes to the new task once")
    func draft() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports)
        window.store.setDraft(page, of: reports)
        #expect(window.store.draft(of: reports) === page)
        #expect(window.store.draft(of: site) == nil)
        #expect(window.owners.isEmpty)

        window.store.giveDraft(of: site, to: otherTask)
        #expect(window.owners.isEmpty)
        window.store.giveDraft(of: reports, to: task)
        #expect(window.owners == [page.bridgeSessionID: task])
        #expect(window.store.draft(of: reports) == nil)
        window.store.giveDraft(of: reports, to: otherTask)
        #expect(window.owners == [page.bridgeSessionID: task])
    }

    @Test("A draft page that another task got meanwhile stays with that task")
    func draftTaken() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports)
        window.store.setDraft(page, of: reports)
        window.owners[page.bridgeSessionID] = otherTask
        #expect(window.store.draft(of: reports) == nil)
        window.store.giveDraft(of: reports, to: task)
        #expect(window.owners == [page.bridgeSessionID: otherTask])
        // It does not come back as a draft when that task gives it up.
        window.owners = [:]
        #expect(window.store.draft(of: reports) == nil)
    }

    @Test("A draft page that the person gives to the open task is no draft any more")
    func draftGiven() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports), other = window.open(in: site)
        window.store.setDraft(page, of: reports)
        window.store.setDraft(other, of: site)
        window.store.give(page, to: otherTask)
        #expect(window.owners == [page.bridgeSessionID: otherTask])
        window.owners = [:]
        #expect(window.store.draft(of: reports) == nil)
        #expect(window.store.draft(of: site) === other)
    }

    @Test("A draft is a page of its workspace, and can be taken back or closed")
    func draftForgotten() {
        let window = Window()
        defer { window.close() }
        let page = window.open(in: reports)
        window.store.setDraft(page, of: site)
        #expect(window.store.draft(of: site) == nil)
        window.store.setDraft(page, of: reports)
        window.store.setDraft(nil, of: reports)
        #expect(window.store.draft(of: reports) == nil)
        window.store.setDraft(page, of: reports)
        window.store.close([page.bridgeSessionID])
        #expect(window.store.draft(of: reports) == nil)
    }

    // MARK: What the browser may do

    @Test("The page of another task keeps what that task may do")
    func policy() {
        let window = Window()
        defer { window.close() }
        let privatePage = window.open(in: reports), own = window.open(in: reports), other = window.open(in: reports)
        let elsewhere = window.open(in: site)
        window.owners = [own.bridgeSessionID: task, other.bridgeSessionID: otherTask]
        let policy = WorkspacePageStore.Policy(adapters: ["github"], isGitHubReadOnly: false)
        window.store.apply(policy, in: reports, openTask: task)
        #expect(window.policies[privatePage.bridgeSessionID] == policy)
        #expect(window.policies[own.bridgeSessionID] == policy)
        #expect(window.policies[other.bridgeSessionID] == .init())
        #expect(window.policies[elsewhere.bridgeSessionID] == .init())
        // A page that opens later has it from the start.
        #expect(window.policies[window.open(in: reports).bridgeSessionID] == policy)
    }

    // MARK: Memory

    @Test("Above the limit the page that was on screen longest ago sleeps")
    func sleep() {
        let window = Window()
        defer { window.close() }
        let pages = (0..<WorkspacePageStore.webViewLimit).map { _ in window.show(window.open(in: reports)) }
        #expect(window.sleeping.isEmpty)
        // The first one is on screen again, so the second one is the oldest.
        window.show(pages[0])
        window.show(window.open(in: site))
        #expect(window.sleeping == [pages[1].bridgeSessionID])
        window.show(window.open(in: site))
        #expect(window.sleeping == [pages[1].bridgeSessionID, pages[2].bridgeSessionID])
    }

    @Test("The page of a task, the draft and a page that cannot sleep stay awake")
    func staysAwake() {
        let window = Window()
        defer { window.close() }
        let pages = (0..<WorkspacePageStore.webViewLimit).map { _ in window.show(window.open(in: reports)) }
        window.owners[pages[0].bridgeSessionID] = task
        window.store.setDraft(pages[1], of: reports)
        window.busy = [pages[2].bridgeSessionID]
        window.show(window.open(in: reports))
        #expect(window.sleeping == [pages[3].bridgeSessionID])
    }

    // MARK: On screen

    @Test("The next page can appear before the one on screen goes")
    func onScreen() {
        let window = Window()
        defer { window.close() }
        let first = window.open(in: reports), second = window.open(in: reports)
        window.store.pageAppeared(first)
        window.store.pageAppeared(second)
        window.store.pageDisappeared(first)
        #expect(window.store.pageOnScreen == second.bridgeSessionID)
        window.store.pageDisappeared(second)
        #expect(window.store.pageOnScreen == nil)
    }

    @Test("Only an empty page that the person opened gets the caret, and once")
    func caret() {
        let window = Window()
        defer { window.close() }
        let empty = window.open(in: reports), full = window.open(in: reports)
        window.store.names.expect("https://example.org", in: full.bridgeSessionID)
        #expect(!window.store.takeCaretRequest(of: empty))
        window.store.requestCaret(in: empty)
        #expect(!window.store.takeCaretRequest(of: full))
        #expect(window.store.takeCaretRequest(of: empty))
        #expect(!window.store.takeCaretRequest(of: empty))
        window.store.requestCaret(in: full)
        #expect(!window.store.takeCaretRequest(of: full))
        // It is there already, and the person can be writing beside it.
        window.store.pageAppeared(empty)
        window.store.requestCaret(in: empty)
        #expect(!window.store.takeCaretRequest(of: empty))
    }

    @Test("The parts of today's window get one browser with nothing in it")
    func emptySession() {
        let window = Window()
        defer { window.close() }
        let session = window.store.emptySession
        #expect(window.store.emptySession === session)
        #expect(session.isPage)
        #expect(!session.isWebViewLoaded)
        #expect(window.store.page(session.bridgeSessionID) == nil)
        session.teardown()
    }

    @Test("With workspace navigation the window asks today's store for no browser", arguments: [
        "ContentView.swift", "ContentView+WorkspaceShelf.swift", "ContentView+WorkspacePages.swift",
        "ContentView+WorkspaceArchive.swift"
    ])
    func noOldSession(file: String) throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Astra/Views")
        let source = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
        // Each one makes a session when there is none.
        let calls = ["session(", "setPresented(", "promoteSharedSession("].map { "browserSessionStore.\($0)" }
        // Every member of the type ends with this line.
        for member in source.components(separatedBy: "\n    }\n") {
            for call in calls {
                guard let place = member.range(of: call) else { continue }
                let before = member[..<place.lowerBound]
                #expect(before.contains("usesWorkspaceShell"), "\(call) in \(file) runs with workspace navigation")
            }
        }
    }
}

/// A window with its tabs, and no web view, no network and no task.
@MainActor
private final class Window {
    var owners: [UUID: ShelfBrowserOwner] = [:]
    var policies: [UUID: WorkspacePageStore.Policy] = [:]
    var loads: [String] = []
    var taken: [UUID] = []
    var sleeping: [UUID] = []
    /// They have a web view, and cannot sleep now.
    var busy: Set<UUID> = []
    /// A task works in them, or waits at them.
    var inUse: Set<UUID> = []
    private var awake: Set<UUID> = []

    let panel: RightPanelPresentationModel
    private(set) var store = WorkspacePageStore()
    private var made: [ShelfBrowserSession] = []

    init() {
        panel = RightPanelPresentationModel(defaults: InMemoryDefaults())
        panel.setUsesShelfTabs(true)
        let registry = ShelfBrowserBridgeRegistry()
        store = WorkspacePageStore(tools: .init(
            make: { [unowned self] profiles in
                let page = ShelfBrowserSession(registry: registry, pageProfiles: profiles)
                made.append(page)
                return page
            },
            load: { [unowned self] _, url, _ in loads.append(url.absoluteString) },
            hasWebView: { [unowned self] in awake.contains($0.bridgeSessionID) },
            sleep: { [unowned self] page in
                let id = page.bridgeSessionID
                guard !busy.contains(id) else { return false }
                awake.remove(id)
                sleeping.append(id)
                return true
            },
            owner: { [unowned self] in owners[$0.bridgeSessionID] },
            isInUse: { [unowned self] in inUse.contains($0.bridgeSessionID) },
            give: { [unowned self] in owners[$0.bridgeSessionID] = $1 },
            take: { [unowned self] page in
                taken.append(page.bridgeSessionID)
                owners[page.bridgeSessionID] = nil
            },
            allow: { [unowned self] in policies[$1.bridgeSessionID] = $0 }
        ))
        store.tabs = panel
    }

    /// An empty page with its tab.
    @discardableResult
    func open(in owner: ShelfFilesOwner) -> ShelfBrowserSession {
        let page = store.newPage(in: owner)
        panel.openShelfTab(.page(page.bridgeSessionID), in: owner)
        return page
    }

    @discardableResult
    func show(_ page: ShelfBrowserSession) -> ShelfBrowserSession {
        awake.insert(page.bridgeSessionID)
        store.pageAppeared(page)
        return page
    }

    func tabs(of owner: ShelfFilesOwner) -> [WorkspaceShelfTab] { panel.shelf(of: owner).tabs }

    func close() { made.forEach { $0.teardown() } }
}
