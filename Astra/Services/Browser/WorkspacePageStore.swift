import AppKit
import Combine

/// The tabs of the pages, which the panel model of the window has. The store
/// asks it only for what does not come from this window: what a page does by
/// itself, and what another window asks for.
@MainActor
protocol WorkspacePageTabs: AnyObject {
    func openShelfPage(_ id: UUID, from opener: UUID, in owner: ShelfFilesOwner)
    func showShelfPage(_ id: UUID, in owner: ShelfFilesOwner)
    func closeShelfPage(_ id: UUID, in owner: ShelfFilesOwner)
}

/// The pages that are open in the shelf of each workspace of this window. They
/// live as long as the window.
///
/// A page is private until the person gives it to a task (`TaskPages`). What the
/// store does with a page is in `Tools`, so that a test needs no web view and no
/// network.
@MainActor
final class WorkspacePageStore: ObservableObject {
    /// Each web view is a process of its own. Above this number the pages that
    /// were on screen longest ago sleep.
    static let webViewLimit = 8

    /// What the browser may do in a workspace, or for one task.
    struct Policy: Equatable {
        var adapters: [String] = []
        var isGitHubReadOnly = true
    }

    struct Tools {
        var make: @MainActor (BrowserPageProfiles) -> ShelfBrowserSession = {
            ShelfBrowserSession(registry: .shared, pageProfiles: $0)
        }
        var load: @MainActor (ShelfBrowserSession, URL, _ source: String) -> Void = { $0.load($1, source: $2) }
        var hasWebView: @MainActor (ShelfBrowserSession) -> Bool = { $0.isWebViewLoaded }
        var sleep: @MainActor (ShelfBrowserSession) -> Bool = { $0.sleep() }
        /// Also the task that gets the page in a moment.
        var owner: @MainActor (ShelfBrowserSession) -> ShelfBrowserOwner? = {
            TaskPages.shared.owner(of: $0) ?? TaskPages.shared.nextOwner(of: $0)
        }
        var isInUse: @MainActor (ShelfBrowserSession) -> Bool = { TaskPages.shared.isInUse($0) }
        var give: @MainActor (ShelfBrowserSession, ShelfBrowserOwner) -> Void = { TaskPages.shared.giveWhenFree($0, to: $1) }
        var take: @MainActor (ShelfBrowserSession) -> Void = { TaskPages.shared.take($0) }
        var allow: @MainActor (Policy, ShelfBrowserSession) -> Void = { policy, page in
            page.setEnabledBrowserAdapters(policy.adapters)
            page.setGitHubReadOnlyMode(policy.isGitHubReadOnly)
        }
    }

    /// The titles and the addresses, for the tabs.
    let names = WorkspacePageNames()
    /// Says that a page closed and the person did not close it here, so another
    /// tab is on screen now.
    let didCloseByItself = PassthroughSubject<Void, Never>()
    /// Another window wants to show a page of this workspace here.
    let isAskedFor = PassthroughSubject<ShelfFilesOwner, Never>()
    weak var tabs: (any WorkspacePageTabs)?
    weak var window: NSWindow?

    private let tools: Tools
    private var pages: [ShelfFilesOwner: [ShelfBrowserSession]] = [:]
    private var profiles: [ShelfFilesOwner: BrowserPageProfiles] = [:]
    private var policies: [ShelfFilesOwner: Policy] = [:]
    /// Published for the composer. The tabs say what else changes.
    @Published private var drafts: [ShelfFilesOwner: UUID] = [:]
    /// The pages that were on screen, the last one at the end.
    private var visits: [UUID] = []
    private(set) var pageOnScreen: UUID?
    private var caretRequest: UUID?

    /// The stores of all windows. One workspace can have pages in several.
    private static let all = NSHashTable<WorkspacePageStore>.weakObjects()

    init(tools: Tools = Tools()) {
        self.tools = tools
        Self.all.add(self)
    }

    /// What the parts of today's window that need a browser get with workspace
    /// navigation. It has no tab, no address and no task, and nothing loads in it.
    private(set) lazy var emptySession = ShelfBrowserSession(
        registry: ShelfBrowserBridgeRegistry(), pageProfiles: BrowserPageProfiles()
    )

    // MARK: Reading

    func page(_ id: UUID) -> ShelfBrowserSession? {
        pages.values.lazy.flatMap { $0 }.first { $0.bridgeSessionID == id }
    }

    func pages(of owner: ShelfFilesOwner) -> [ShelfBrowserSession] { pages[owner] ?? [] }

    /// The workspace that has this page in its shelf.
    func workspace(of id: UUID) -> ShelfFilesOwner? {
        pages.first { $0.value.contains { $0.bridgeSessionID == id } }?.key
    }

    func isEmpty(_ page: ShelfBrowserSession) -> Bool {
        WorkspacePageAddress.isBlank(names[page.bridgeSessionID].address)
    }

    // MARK: Opening

    /// An empty page. The caller gives it a tab.
    func newPage(in owner: ShelfFilesOwner) -> ShelfBrowserSession {
        let profiles = profiles[owner] ?? BrowserPageProfiles()
        self.profiles[owner] = profiles
        let page = tools.make(profiles)
        let id = page.bridgeSessionID
        pages[owner, default: []].append(page)
        tools.allow(policies[owner] ?? Policy(), page)
        page.openPage = { [weak self] in self?.openPage(from: id) }
        page.closePage = { [weak self] in self?.closeByItself(id) }
        names.follow(page)
        return page
    }

    /// The empty page that is there, or a new one: several of them are of no use.
    /// One that a task has is not empty for the person.
    func emptyPage(in owner: ShelfFilesOwner) -> ShelfBrowserSession {
        pages(of: owner).last { isEmpty($0) && tools.owner($0) == nil } ?? newPage(in: owner)
    }

    /// The page that shows this address, or a new one for it.
    func page(showing address: URL, in owner: ShelfFilesOwner, source: String) -> ShelfBrowserSession {
        if let open = pages(of: owner).last(where: {
            WorkspacePageAddress.isSame(names[$0.bridgeSessionID].address, address)
        }) {
            // The file can be another one by now, and nothing tells the page. A
            // task that works in it knows what it does to the file.
            if address.isFileURL, !tools.isInUse(open) { tools.load(open, address, source) }
            return open
        }
        let page = newPage(in: owner)
        names.expect(address.absoluteString, in: page.bridgeSessionID)
        tools.load(page, address, source)
        return page
    }

    private func openPage(from opener: UUID) -> ShelfBrowserSession? {
        // Without a tab nobody could see it, so the link opens in its own page.
        guard let owner = workspace(of: opener), let tabs else { return nil }
        let page = newPage(in: owner)
        tabs.openShelfPage(page.bridgeSessionID, from: opener, in: owner)
        return page
    }

    // MARK: Closing

    /// The page is gone for good. A task that had it goes on without it.
    func close(_ ids: [UUID]) {
        for id in ids {
            guard let owner = workspace(of: id), let page = page(id) else { continue }
            if drafts[owner] == id { drafts[owner] = nil }
            pages[owner]?.removeAll { $0 === page }
            visits.removeAll { $0 == id }
            if pageOnScreen == id { pageOnScreen = nil }
            if caretRequest == id { caretRequest = nil }
            names.forget(id)
            page.openPage = nil
            page.closePage = nil
            tools.take(page)
            page.teardown()
        }
    }

    /// The workspace is archived or deleted, for every window. Its sign-ins go
    /// too.
    static func closeAll(of owner: ShelfFilesOwner) {
        for store in all.allObjects { store.closeAll(of: owner) }
    }

    /// The window closes. Its views can stay for a while, and their pages would
    /// go on out of sight.
    func closeAll() {
        for owner in Array(pages.keys) { closeAll(of: owner) }
    }

    func closeAll(of owner: ShelfFilesOwner) {
        let ids = pages(of: owner).map(\.bridgeSessionID)
        for id in ids { tabs?.closeShelfPage(id, in: owner) }
        close(ids)
        pages[owner] = nil
        profiles[owner] = nil
        policies[owner] = nil
        if !ids.isEmpty { didCloseByItself.send() }
    }

    /// The pages of this window that a task works in or waits at.
    var pagesInUse: Int { pages.values.joined().filter(tools.isInUse).count }

    /// Today's navigation has the window again, and gives each task a browser of
    /// its own. The pages stay for the time that this one comes back.
    func makeAllPrivate() {
        for page in pages.values.joined() where tools.owner(page) != nil { tools.take(page) }
    }

    private func closeByItself(_ id: UUID) {
        guard let owner = workspace(of: id) else { return }
        tabs?.closeShelfPage(id, in: owner)
        close([id])
        didCloseByItself.send()
    }

    // MARK: Another window

    /// For a task that is open in one window and has a page in another one.
    static func showInItsWindow(_ id: UUID) {
        for store in all.allObjects {
            guard let owner = store.workspace(of: id) else { continue }
            store.tabs?.showShelfPage(id, in: owner)
            store.isAskedFor.send(owner)
            store.window?.makeKeyAndOrderFront(nil)
            return
        }
    }

    // MARK: Giving

    /// To the task that is open. The page is no longer the one of the next new
    /// task: it would get it back without a click when this one is done with it.
    func give(_ page: ShelfBrowserSession, to task: ShelfBrowserOwner) {
        let id = page.bridgeSessionID
        if drafts.values.contains(id) { drafts = drafts.filter { $0.value != id } }
        tools.give(page, task)
    }

    // MARK: The page of the next new task

    /// Nil when the page went to another task meanwhile.
    func draft(of owner: ShelfFilesOwner) -> ShelfBrowserSession? {
        guard let page = drafts[owner].flatMap(page), tools.owner(page) == nil else { return nil }
        return page
    }

    func setDraft(_ page: ShelfBrowserSession?, of owner: ShelfFilesOwner) {
        let page = page.flatMap { page in pages(of: owner).first { $0 === page } }
        drafts[owner] = page?.bridgeSessionID
    }

    /// The new task gets the page that was waiting for it. Before its first run.
    func giveDraft(of owner: ShelfFilesOwner, to task: ShelfBrowserOwner) {
        guard drafts[owner] != nil else { return }
        let page = draft(of: owner)
        drafts[owner] = nil
        if let page { tools.give(page, task) }
    }

    // MARK: What the browser may do

    /// For the private pages of the workspace and for the page of the open task.
    /// The page of another task keeps what that task may do.
    func apply(_ policy: Policy, in owner: ShelfFilesOwner, openTask: ShelfBrowserOwner?) {
        policies[owner] = policy
        for page in pages(of: owner) {
            let task = tools.owner(page)
            if task == nil || task == openTask { tools.allow(policy, page) }
        }
    }

    // MARK: On screen

    func pageAppeared(_ page: ShelfBrowserSession) {
        let id = page.bridgeSessionID
        pageOnScreen = id
        visits.removeAll { $0 == id }
        visits.append(id)
        page.setPresented(true)
        letPagesSleep()
    }

    /// The next page can appear before this one goes.
    func pageDisappeared(_ page: ShelfBrowserSession) {
        if pageOnScreen == page.bridgeSessionID { pageOnScreen = nil }
        page.setPresented(false)
    }

    /// The person opened this page, and did not only come back to its workspace.
    /// An empty one then has the caret in its address.
    func requestCaret(in page: ShelfBrowserSession) {
        guard isEmpty(page), pageOnScreen != page.bridgeSessionID else { return }
        caretRequest = page.bridgeSessionID
    }

    /// Read once, by the page that appears.
    func takeCaretRequest(of page: ShelfBrowserSession) -> Bool {
        guard caretRequest == page.bridgeSessionID else { return false }
        caretRequest = nil
        return true
    }

    /// Never the page on screen, the page of a task, or the one that waits for a
    /// task. A page that cannot sleep now counts, and the next one takes its turn.
    private func letPagesSleep() {
        let awake = pages.values.joined().filter { $0.bridgeSessionID == pageOnScreen || tools.hasWebView($0) }
        var excess = awake.count - Self.webViewLimit
        guard excess > 0 else { return }
        let waiting = Set(drafts.values)
        let candidates = awake
            .filter { $0.bridgeSessionID != pageOnScreen && !waiting.contains($0.bridgeSessionID) && tools.owner($0) == nil }
            .map { (page: $0, visit: visits.firstIndex(of: $0.bridgeSessionID) ?? -1) }
            .sorted { $0.visit < $1.visit }
        for candidate in candidates where excess > 0 {
            if tools.sleep(candidate.page) { excess -= 1 }
        }
    }
}
