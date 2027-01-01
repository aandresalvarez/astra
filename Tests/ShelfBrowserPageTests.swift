import Foundation
import Testing
import WebKit
@testable import ASTRA

@Suite("A page in the shelf", .serialized)
@MainActor
struct ShelfBrowserPageTests {
    private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }

    /// As a request of an agent does it.
    private func asTask(_ body: () -> Void) {
        ShelfBrowserPageLease.$current.withValue(ShelfBrowserPageLease(generation: UUID(), tokens: []), operation: body)
    }

    // MARK: - Profile

    @Test("A page that the person opens shares the sign-in of a page of the same site, and of no other")
    func profileOfThePerson() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let mail = f.page(), docs = f.page(), other = f.page()
        mail.prepareToLoad(try url("https://mail.example.org/"))
        docs.prepareToLoad(try url("https://docs.example.org/"))
        other.prepareToLoad(try url("https://example.com/"))
        #expect(mail.pageLife.profile != nil && docs.pageLife.profile === mail.pageLife.profile)
        #expect(other.pageLife.profile !== mail.pageLife.profile)
        // Alone with its profile, it keeps it wherever the person goes.
        let first = other.pageLife.profile
        other.prepareToLoad(try url("https://mail.example.org/"))
        #expect(other.pageLife.profile === first)
    }

    @Test("A page that goes to another site leaves a profile that another page has too")
    func leavingASharedProfile() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let mail = f.page(), docs = f.page()
        mail.prepareToLoad(try url("https://mail.example.org/"))
        docs.prepareToLoad(try url("https://docs.example.org/"))
        let shared = mail.pageLife.profile, view = docs.webView
        #expect(docs.pageLife.profile === shared)
        docs.prepareToLoad(try url("about:blank"))
        docs.prepareToLoad(try url("https://example.org/again"))
        // The page of a task is not the person's, wherever the task goes with it.
        asTask { docs.prepareToLoad(URL(string: "https://example.com/")!) }
        #expect(docs.pageLife.profile === shared && docs.webView === view)

        docs.prepareToLoad(try url("https://example.com/"))
        #expect(docs.pageLife.profile !== shared && docs.pageLife.profile?.sites == ["example.com"])
        #expect(!docs.isWebViewLoaded && shared?.sites == ["example.org"])
        // Now nobody shares either of them, so both stay.
        let own = docs.pageLife.profile
        docs.prepareToLoad(try url("https://docs.example.org/"))
        mail.prepareToLoad(try url("https://example.com/"))
        #expect(docs.pageLife.profile === own && mail.pageLife.profile === shared)
    }

    @Test("A link to another site keeps the profile, and the person can go back to where they were")
    func linkToAnotherSite() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let mail = f.page(), docs = f.page(), later = f.page()
        let home = try url("https://example.org/"), away = try url("https://example.com/")
        mail.prepareToLoad(home)
        docs.prepareToLoad(home)
        let shared = docs.pageLife.profile
        docs.pageLife.visited(away, in: f.profiles)
        docs.prepareToLoad(home)
        docs.prepareToLoad(away)
        #expect(docs.pageLife.profile === shared)
        // Two sites are in it now, so a new page gets one of its own.
        later.prepareToLoad(home)
        #expect(later.pageLife.profile !== shared)
        // The other page was never there.
        mail.prepareToLoad(away)
        #expect(mail.pageLife.profile !== shared)
    }

    @Test("A page that is closed shares its profile no more")
    func closedPageLeavesItsProfile() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let mail = f.page(), docs = f.page()
        mail.prepareToLoad(try url("https://example.org/"))
        docs.prepareToLoad(try url("https://example.org/"))
        let shared = docs.pageLife.profile
        #expect(shared?.isShared(besides: docs.pageLife) == true)
        mail.teardown()
        #expect(shared?.isShared(besides: docs.pageLife) == false)
        docs.prepareToLoad(try url("https://example.com/"))
        #expect(docs.pageLife.profile === shared)
    }

    // MARK: - The controlled browser

    private func tab(_ id: String, _ address: String) -> DevToolsPage {
        DevToolsPage(id: id, type: "page", title: id, url: address, webSocketDebuggerURL: "ws://127.0.0.1/\(id)")
    }

    @Test("A page stays in its tab of the controlled browser, and takes no other one when it is gone")
    func tabOfThePage() throws {
        typealias Browser = ControlledBrowserController
        let address = "https://example.org/"
        let mine = tab("mine", "https://example.com/"), other = tab("other", address), empty = tab("empty", "about:blank")
        #expect(try Browser.tab(of: [other, mine], showing: address, kept: "mine").id == "mine")
        #expect(throws: ControlledBrowserError.self) { try Browser.tab(of: [other], showing: address, kept: "mine") }
        // Without one of its own, as before: the address, then any web page.
        #expect(try Browser.tab(of: [mine, other], showing: address, kept: nil).id == "other")
        #expect(try Browser.tab(of: [empty, mine], showing: "", kept: nil).id == "mine")
        #expect(try Browser.tab(of: [empty], showing: "", kept: nil).id == "empty")
        #expect(throws: ControlledBrowserError.self) { try Browser.tab(of: [], showing: "", kept: nil) }

        let f = try TaskPageFixture()
        defer { f.close() }
        let old = ShelfBrowserSession(registry: f.registry)
        defer { old.teardown() }
        #expect(f.page().controlledBrowser.keepsTab && !old.controlledBrowser.keepsTab)
    }

    @Test("A task that opens the first address gets no sign-in of another page, and gives none away")
    func profileOfTheTask() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let mine = f.page(), given = f.page(), later = f.page()
        let address = try url("https://example.org/")
        mine.prepareToLoad(address)
        asTask { given.prepareToLoad(address) }
        #expect(given.pageLife.profile != nil && given.pageLife.profile !== mine.pageLife.profile)
        #expect(given.pageLife.profile?.sites.isEmpty == true)
        mine.prepareToLoad(try url("https://mail.example.org/"))
        later.prepareToLoad(address)
        #expect(later.pageLife.profile === mine.pageLife.profile)
    }

    @Test("A site counts as visited only when the person went there")
    func visitedSites() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        page.prepareToLoad(try url("https://example.org/"))
        #expect(page.pageLife.profile?.sites == ["example.org"] && page.pageLife.personLoads)
        let view = page.webView
        page.webView(view, didStartProvisionalNavigation: nil)
        #expect(!page.pageLife.taskLoads && !page.pageLife.personLoads)
        page.webView(view, didFinish: nil)

        // The task is at work, so what the page does now is not the person's.
        page.webView(view, didStartProvisionalNavigation: nil)
        #expect(page.pageLife.taskLoads)
        page.webView(view, didFinish: nil)
        f.pages.takeOver(page)
        page.webView(view, didStartProvisionalNavigation: nil)
        #expect(!page.pageLife.taskLoads)
        page.webView(view, didFinish: nil)
        f.pages.giveBack(page)

        // A load of the person that never began does not cover one of the task.
        page.prepareToLoad(try url("https://example.org/#part"))
        #expect(await ask("POST", "/click").statusCode == 200)
        page.webView(view, didStartProvisionalNavigation: nil)
        #expect(page.pageLife.taskLoads)
    }

    @Test("A view that was made before the first address does not keep cookies of its own")
    func viewBeforeProfile() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        _ = page.webView
        page.prepareToLoad(try url("https://example.org/"))
        #expect(!page.isWebViewLoaded)
        #expect(page.webView.configuration.websiteDataStore === page.pageLife.profile?.websiteData)
        // The second address stays in the same view.
        let view = page.webView
        page.prepareToLoad(try url("https://example.com/"))
        #expect(page.webView === view)
    }

    @Test("A page opens no window without a click, and a browser without tabs does as before")
    func windowsWithoutClick() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let old = ShelfBrowserSession(registry: f.registry)
        defer { old.teardown() }
        #expect(!f.page().webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        #expect(old.webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
    }

    // MARK: - Windows

    private func window(of page: ShelfBrowserSession) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = page.webView.configuration.websiteDataStore
        return configuration
    }

    @Test("A link of the person opens a private page with the sign-in of its opener and scripts of its own")
    func windowOfThePerson() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        page.prepareToLoad(try url("https://example.org/"))
        // A command that only reads opens no window.
        #expect(await ask("GET", "/snapshot").statusCode == 200)
        let opened = f.page()
        page.openPage = { opened }
        let configuration = window(of: page), scripts = configuration.userContentController

        let view = page.openWindow(URLRequest(url: try url("about:blank")), with: configuration, from: page.webView)

        #expect(view != nil && view === opened.webView)
        #expect(opened.pageLife.profile === page.pageLife.profile)
        #expect(opened.webView.configuration.websiteDataStore === page.webView.configuration.websiteDataStore)
        #expect(configuration.userContentController !== scripts)
        #expect(opened.boundOwner == nil && f.pages.owner(of: opened) == nil && f.pages.page(of: f.a) === page)
    }

    @Test("A link of the task opens in its page, also a moment after its command")
    func windowOfTheTask() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let (page, _, ask) = try await f.workingPage()
        var asked = 0
        page.openPage = { asked += 1; return f.page() }
        let request = URLRequest(url: try url("about:blank"))
        let command = SuspendedPageCommand()
        page.bridgeCommandHandlerForTesting = { _ in await command.pause(); return .json(["ok": true]) }
        #expect(page.pageLife.agentLeft == nil)
        let click = Task { await ask("POST", "/click") }
        await command.waitForStart()
        #expect(page.openWindow(request, with: window(of: page), from: page.webView) == nil && asked == 0)
        await command.resume()
        #expect(await click.value.statusCode == 200)
        #expect(page.pageLife.agentLeft != nil)

        page.pageLife.agentLeft = .distantFuture
        #expect(page.openWindow(request, with: window(of: page), from: page.webView) == nil && asked == 0)
        page.pageLife.agentLeft = .distantPast
        #expect(page.openWindow(request, with: window(of: page), from: page.webView) != nil && asked == 1)
    }

    @Test("Where no page can be made the link opens in the same page")
    func windowWithoutTabs() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(page.openWindow(URLRequest(url: try url("about:blank")), with: window(of: page), from: page.webView) == nil)
    }

    @Test("A page closes itself only when another page opened it")
    func closeByScript() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page(), opened = f.page()
        var closed: [String] = []
        page.closePage = { closed.append("page") }
        opened.closePage = { closed.append("opened") }
        page.openPage = { opened }
        page.webViewDidClose(page.webView)
        #expect(closed.isEmpty)
        #expect(page.openWindow(URLRequest(url: try url("about:blank")), with: window(of: page), from: page.webView) != nil)
        opened.webViewDidClose(page.webView)
        #expect(closed.isEmpty)
        opened.webViewDidClose(opened.webView)
        #expect(closed == ["opened"])
    }

    // MARK: - Sleep

    @Test("Only a private page with something to come back to can sleep")
    func whoSleeps() throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let empty = f.page()
        #expect(!empty.sleep())
        _ = empty.webView
        #expect(!empty.sleep() && !empty.isAsleep)
        let old = ShelfBrowserSession(registry: f.registry)
        defer { old.teardown() }
        _ = old.webView
        #expect(!old.sleep())
    }

    @Test("A page that sleeps keeps its address and title, and comes back when it is shown or given")
    func sleepAndWake() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-page-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("notes.html")
        try "<title>Notes</title><p>One</p>".write(to: file, atomically: true, encoding: .utf8)

        let page = f.page()
        page.setPresented(true)
        page.load(file)
        try #require(try await loaded(page, title: "Notes"))
        let address = page.currentURL, profile = page.pageLife.profile
        #expect(!page.sleep())
        page.setPresented(false)
        #expect(f.pages.give(page, to: f.a) && !page.sleep())
        f.pages.take(page)

        #expect(page.sleep() && page.isAsleep && !page.isWebViewLoaded)
        #expect(!page.sleep())
        _ = await turns { false }
        page.publishBridgeState()
        #expect(page.currentURL == address && page.pageTitle == "Notes" && page.pageLife.profile === profile)

        page.setPresented(true)
        #expect(!page.isAsleep && page.isWebViewLoaded && page.currentURL == address)
        #expect(try await loaded(page, title: "Notes"))
        #expect(page.currentURL == address && page.pageLife.profile === profile)

        page.setPresented(false)
        #expect(page.sleep())
        #expect(f.pages.give(page, to: f.a) && !page.isAsleep && page.isWebViewLoaded)
    }

    private func loaded(_ page: ShelfBrowserSession, title: String) async throws -> Bool {
        for _ in 0..<1_000 {
            if page.pageTitle == title, !page.isLoading, !page.webView.isLoading, !page.pageLife.isWaking { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
