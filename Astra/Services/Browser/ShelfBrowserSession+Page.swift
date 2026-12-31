import Foundation
import WebKit

/// A session that is a page in the shelf of a workspace: what waits for the
/// person, whose cookies it has, the windows it opens and its sleep.
extension ShelfBrowserSession {
    /// Whether what runs now may go on in the page. Always, unless it is a
    /// request of an agent that lost the page or that nobody waits for.
    var hasPageLease: Bool { (try? checkPageLease()) != nil }

    // MARK: While the person has the page

    /// One look at whether the request can act now. It returns an answer for a
    /// request that does not get to the page, and nil when the caller has to
    /// look again: the wait is over, or there was none.
    func answerWithoutPage(to request: BrowserBridgeRequest, deadline: inout TimeInterval?) async -> BrowserBridgeResponse? {
        guard let gate else { return nil }
        let route = ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path)
        gate.asked(TaskPageActivity(route, body: request.body))
        guard Self.waitsForPerson(route) else {
            guard route == .health, let hold = gate.use.hold else { return nil }
            gate.change { $0.told() }
            return TaskPageAnswers.health(while: hold)
        }
        await lookForSignIn()
        guard let hold = gate.use.hold else { return nil }

        let end = deadline ?? gate.deadline()
        deadline = end
        await gate.wait(until: end)
        // Its caller is gone, so nobody reads this. It must not act later.
        if Task.isCancelled { return TaskPageAnswers.held(hold) }
        guard self.gate === gate, gate.use.hold != nil else {
            // The person can give the page back where it still asks for a sign-in.
            await lookForSignIn()
            return nil
        }
        guard gate.isOver(end) else { return nil }
        gate.change { $0.told() }
        return TaskPageAnswers.held(gate.use.hold ?? hold)
    }

    /// The last look at an answer before the agent reads it. The caller looks
    /// after it whether the page is still the one of the task.
    func lastLook(
        at response: BrowserBridgeResponse, to request: BrowserBridgeRequest, lease: ShelfBrowserPageLease
    ) async -> BrowserBridgeResponse {
        let route = ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path)
        guard let gate, Self.waitsForPerson(route) else { return response }
        // What the command opened or clicked can lead to a sign-in, and the
        // agent may end its turn there without another request.
        let activity = TaskPageActivity(route, body: request.body)
        if activity == .opening || activity == .changing, gate.takeovers == lease.takeovers { await lookForSignIn() }
        guard self.gate === gate else { return response }

        let hold = gate.use.hold
        let answer = gate.takeovers == lease.takeovers
            ? response : TaskPageAnswers.takenOver(response, isGivenBack: hold != .person)
        guard let hold else { return answer }
        // Nobody reads the answer to a caller that is gone.
        let isRead = !Task.isCancelled
        gate.change { if isRead { $0.told() } else { $0.held() } }
        return hold == .signIn ? TaskPageAnswers.adding(hold, to: answer) : answer
    }

    func hasToWait(_ request: BrowserBridgeRequest) -> Bool {
        gate?.use.hold != nil
            && Self.waitsForPerson(ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path))
    }

    private static func waitsForPerson(_ route: ShelfBrowserBridgeRoute?) -> Bool {
        guard let route else { return false }
        return !route.isAvailableWhenBridgeDisabled
    }

    /// For a request of several steps, before its next one.
    func holdBeforeNextStep() async -> [String: Any]? {
        await lookForSignIn()
        return holdNow()
    }

    func holdNow() -> [String: Any]? {
        guard let gate, let hold = gate.use.hold else { return nil }
        gate.change { $0.told() }
        return hold.answer
    }

    /// The steps that were done stay done, and the agent reads which.
    static func stopped(by held: [String: Any], after results: [[String: Any]]) -> [String: Any] {
        held.merging([
            "results": results, "stopped": true, "stopReason": held["error"] ?? ""
        ]) { current, _ in current }
    }

    /// A loop that looks at the page has nothing to look for any more: its
    /// request was cancelled, or the person took the page.
    var stopsWaitingForPage: Bool { isPage && (Task.isCancelled || !hasPageLease) }

    // MARK: Sign-in

    /// Only while a run uses the page: a page that nobody waits for can ask
    /// what it wants.
    func lookForSignIn() async {
        guard let gate, var look = await signInLook(for: gate) else { return }
        // A page that knows the person passes by itself, and a task that stopped
        // there would wait for nothing. It can go over several addresses.
        for _ in 0..<PageSignIn.passingLooks where !look.asksForASecret {
            await gate.clock.sleep(PageSignIn.passingTime)
            if isUsingControlledBrowser, controlledBrowser.isRunning { await controlledBrowser.refreshStatus() }
            guard !Task.isCancelled, let next = await signInLook(for: gate) else { return }
            let stays = next.address == look.address && !isLoadingNow
            look = next
            if stays { break }
        }
        gate.change { $0.needsSignIn(at: look.address) }
        AppLogger.audit(.shelfBrowserAction, category: "Browser", taskID: gate.owner.taskID, fields: [
            "action": "task_page", "phase": "sign_in_needed", "session_id": bridgeSessionID.uuidString,
            "known_host": String(PageSignIn.isSignInHost(look.address))
        ])
    }

    /// Nil when the page asks for no sign-in, or nobody waits for it.
    private func signInLook(for gate: TaskPageGate) async -> PageSignIn.Look? {
        guard let address = signInAddress(for: gate) else { return nil }
        let isSignInHost = PageSignIn.isSignInHost(address)
        let look = await lookAtFields() ?? (isSignInHost ? PageSignIn.Look(address: address, fields: []) : nil)
        // A page that loads has its new address before its new content. What the
        // old content asks for says nothing about the new address.
        guard let look, self.gate === gate, let now = signInAddress(for: gate),
              PageSignIn.place(of: now) == PageSignIn.place(of: look.address),
              PageSignIn.isNeeded(at: look.address, fields: look.fields) else { return nil }
        return look
    }

    /// The controlled browser does not say it. A page without a web view has
    /// only what its loads told.
    private var isLoadingNow: Bool {
        guard !isUsingControlledBrowser else { return false }
        return isWebViewLoaded ? webView.isLoading : pageLife.isLoadOpen
    }

    private func signInAddress(for gate: TaskPageGate) -> String? {
        let address = pageLife.signInLookForTesting?().address ?? addressNow
        return gate.use.mayAskForSignIn(at: address) && PageSignIn.isPossible(at: address) ? address : nil
    }

    /// Only of the embedded page. The controlled browser has no quick way to
    /// read them: a snapshot of the whole page before each command. There the
    /// known hosts count, and typing a password is refused anyway.
    private func lookAtFields() async -> PageSignIn.Look? {
        if let look = pageLife.signInLookForTesting { return look() }
        guard !isUsingControlledBrowser, isWebViewLoaded else { return nil }
        let webView = webView
        let json: String = await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            // A world of its own: the page cannot change what the script sees.
            webView.evaluateJavaScript(PageSignIn.script, in: nil, in: .defaultClient) { result in
                answer.give((try? result.get()) as? String ?? "")
            }
            // A page that hangs must not hold the request for ever.
            Task {
                try? await Task.sleep(for: .seconds(2))
                answer.give("")
            }
        }
        return PageSignIn.look(fromJSON: json)
    }

    // MARK: Profile

    /// Before the page loads an address that somebody asked for.
    func prepareToLoad(_ url: URL) {
        guard let pageProfiles else { return }
        let isTask = ShelfBrowserPageLease.current != nil
        pageLife.isWaking = false
        if pageLife.profile == nil || (!isTask && pageLife.hasToLeaveProfile(for: url)) {
            let old = pageLife.profile
            pageLife.profile = isTask ? pageProfiles.make() : pageProfiles.profile(for: url)
            // A view that was made before has other cookies.
            if isWebViewLoaded, pageLife.profile !== old {
                releaseWebView()
                objectWillChange.send()
            }
        }
        pageLife.personLoads = !isTask
        if !isTask { pageLife.visited(url, in: pageProfiles) }
    }

    func makePageConfiguration(pageReadMessageHandler: WKScriptMessageHandler) -> WKWebViewConfiguration {
        if let configuration = pageLife.windowConfiguration {
            // WebKit hands over the scripts and the handlers of the opener.
            configuration.userContentController = WKUserContentController()
            ShelfBrowserWebViewConfigurationFactory.addPageReader(to: configuration, handler: pageReadMessageHandler)
            return configuration
        }
        return ShelfBrowserWebViewConfigurationFactory.makeEmbeddedConfiguration(
            pageReadMessageHandler: pageReadMessageHandler,
            websiteData: pageLife.profile?.websiteData,
            opensWindowsWithoutClick: false
        )
    }

    // MARK: Windows

    /// A link of the person opens a page of its own. A link of the task opens
    /// here: the task has only this page, and the new one is private.
    func openWindow(_ request: URLRequest, with configuration: WKWebViewConfiguration, from webView: WKWebView) -> WKWebView? {
        guard !isTaskClick, let page = openPage?() else {
            webView.load(request)
            return nil
        }
        if let window = page.takeWindow(configuration, of: self) { return window }
        if let url = request.url { page.load(url) }
        return nil
    }

    /// A command that only reads opens no window, so a link that the person
    /// clicks meanwhile is still theirs.
    func agentLeft(after request: BrowserBridgeRequest) {
        let route = ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path)
        guard let activity = TaskPageActivity(route, body: request.body), activity != .reading else { return }
        pageLife.agentLeft = Date()
    }

    /// The page can open the window a moment after the click.
    private var isTaskClick: Bool {
        hasAgentRequest || pageLife.agentLeft.map { Date().timeIntervalSince($0) < 1 } ?? false
    }

    /// The view has to come from the configuration that WebKit made for it, so
    /// the page must not have one yet.
    private func takeWindow(_ configuration: WKWebViewConfiguration, of opener: ShelfBrowserSession) -> WKWebView? {
        guard isPage, self !== opener, !isClosed, boundOwner == nil, !isWebViewLoaded, pageLife.profile == nil else { return nil }
        pageLife.profile = opener.pageLife.profile
        pageLife.isOpenedByPage = true
        pageLife.windowConfiguration = configuration
        defer { pageLife.windowConfiguration = nil }
        return webView
    }

    @objc(webViewDidClose:)
    func webViewDidClose(_ webView: WKWebView) {
        guard isPage, pageLife.isOpenedByPage, isCurrent(webView) else { return }
        closePage?()
    }

    // MARK: Loads

    @objc(webView:didStartProvisionalNavigation:)
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        guard isPage, isCurrent(webView), !pageLife.isWaking else { return }
        let isTaskAtWork = hasAgentRequest || (gate?.use.isAtWork == true && gate?.use.hold == nil)
        // A page that the task opened can go on to another address by itself.
        let goesOn = pageLife.taskLoads && pageLife.isLoadOpen
        pageLife.taskLoads = !pageLife.personLoads && (isTaskAtWork || goesOn)
        pageLife.personLoads = false
        pageLife.isLoadOpen = true
    }

    @objc(webView:didCommitNavigation:)
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        guard isPage, isCurrent(webView), !pageLife.isWaking, !pageLife.taskLoads, let url = webView.url else { return }
        pageLife.visited(url, in: pageProfiles)
    }

    @objc(webView:didFinishNavigation:)
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        guard isPage, isCurrent(webView) else { return }
        pageLife.isWaking = false
        pageLife.isLoadOpen = false
        guard gate != nil else { return }
        Task { await lookForSignIn() }
    }

    @objc(webView:didFailNavigation:withError:)
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        guard isPage, isCurrent(webView) else { return }
        pageLife.isLoadOpen = false
    }

    @objc(webView:didFailProvisionalNavigation:withError:)
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        guard isPage, isCurrent(webView) else { return }
        pageLife.isLoadOpen = false
    }

    // MARK: Sleep

    /// Asleep, or on the way back: there is no web view that knows better.
    var keepsAddress: Bool { isAsleep || (pageLife.isWaking && addressNow == currentURL) }

    /// Whether what a web view says about the page is shown. A page that wakes
    /// has nothing to say until it is loaded.
    func shows(_ value: String, of webView: WKWebView) -> Bool {
        guard isPage else { return true }
        return isCurrent(webView) && !(pageLife.isWaking && value.isEmpty)
    }

    /// An address that shows the same page again.
    var canLoadAgain: Bool {
        guard let scheme = URL(string: currentURL)?.scheme?.lowercased() else { return false }
        return ["http", "https", "file"].contains(scheme)
    }
}

/// Gives the first of several answers and drops the others.
@MainActor
private final class FirstAnswer {
    private var continuation: CheckedContinuation<String, Never>?

    init(_ continuation: CheckedContinuation<String, Never>) { self.continuation = continuation }

    func give(_ answer: String) {
        continuation?.resume(returning: answer)
        continuation = nil
    }
}
