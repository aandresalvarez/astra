import ASTRACore
import Foundation
import Testing
@testable import ASTRA

/// Two tasks with the same UUID in one registry, and pages that can be given to
/// them. Nothing in it is shared with another test.
@MainActor
final class TaskPageFixture {
    let tasks: BrowserOwnerFixture
    let clock = ManualPageClock()
    let pages: TaskPages
    let profiles = BrowserPageProfiles()
    let a: ShelfBrowserOwner
    let b: ShelfBrowserOwner
    private var sessions: [ShelfBrowserSession] = []

    var registry: ShelfBrowserBridgeRegistry { tasks.registry }

    init() throws {
        tasks = try BrowserOwnerFixture(registry: ShelfBrowserBridgeRegistry())
        pages = TaskPages(clock: clock.clock)
        a = ShelfBrowserOwner(tasks.a)
        b = ShelfBrowserOwner(tasks.b)
    }

    func page() -> ShelfBrowserSession {
        let page = ShelfBrowserSession(registry: registry, pageProfiles: profiles)
        // No test loads a real page, so none can look like a sign-in by itself.
        page.pageLife.signInLookForTesting = { PageSignIn.Look(address: "https://example.org/", fields: []) }
        page.bridgeCommandHandlerForTesting = { _ in .json(["ok": true]) }
        sessions.append(page)
        return page
    }

    /// A page of task A, and a run of it that has the page and used it.
    func workingPage() async throws -> (page: ShelfBrowserSession, run: ShelfBrowserRun, ask: PageCaller) {
        let page = page()
        try #require(pages.give(page, to: a))
        let run = try await begin()
        let ask = PageCaller(page: page, token: run.token)
        #expect(await ask("GET", "/snapshot").statusCode == 200)
        #expect(pages.state(of: page, isRunning: true) == .working)
        return (page, run, ask)
    }

    /// A launch of task A as the app makes it: it reads the environment first.
    func begin(runID: UUID = UUID(), pageChanges: TaskPageChanges = .free) async throws -> ShelfBrowserRun {
        registry.runBegan(of: a, runID: runID, environment: try await tasks.waitForEnvironment(tasks.a), pageChanges: pageChanges)
    }

    func close() { for session in sessions { session.teardown() } }
}

extension ShelfBrowserSession {
    /// A page for a test that needs no task. It shares nothing with another test.
    static func pageForTesting(registry: ShelfBrowserBridgeRegistry = ShelfBrowserBridgeRegistry()) -> ShelfBrowserSession {
        ShelfBrowserSession(registry: registry, pageProfiles: BrowserPageProfiles())
    }
}

/// Sends requests to a page past the network, as the listener does. It keeps
/// the address of the page of that moment.
@MainActor
struct PageCaller {
    let route: BrowserBridgeServer.RouteHandler
    var token: String?

    init(page: ShelfBrowserSession, token: String?) {
        route = page.makeBridgeRoute()
        self.token = token
    }

    func callAsFunction(_ method: String, _ path: String, _ body: String = "") async -> BrowserBridgeResponse {
        await send(BrowserBridgeRequest(method: method, path: path, headers: [:], queryItems: [:], body: Data(body.utf8)))
    }

    /// As `astra-browser` does with these words.
    func callAsFunction(_ words: [String]) async throws -> BrowserBridgeResponse {
        try await send(.sent(words))
    }

    private func send(_ request: BrowserBridgeRequest) async -> BrowserBridgeResponse {
        await route(BrowserBridgeRequest(
            method: request.method, path: request.path, headers: token.map { ["authorization": "Bearer \($0)"] } ?? [:],
            queryItems: request.queryItems, body: request.body
        ))
    }
}

extension BrowserBridgeRequest {
    /// What `astra-browser` sends for these words.
    static func sent(_ words: [String]) throws -> BrowserBridgeRequest {
        let request = try #require(try BrowserToolRequest.make(for: words) { try? String(contentsOfFile: $0, encoding: .utf8) })
        return BrowserBridgeRequest(
            method: request.method, path: request.path, headers: [:],
            queryItems: Dictionary(uniqueKeysWithValues: request.queryItems.map { ($0.name, $0.value ?? "") }), body: request.body ?? Data()
        )
    }
}

extension BrowserBridgeResponse {
    var error: String? { object?["error"] as? String }
    var object: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
}

/// Time that only the test moves.
final class ManualPageClock: @unchecked Sendable {
    private struct Sleeper { let end: TimeInterval; let wake: CheckedContinuation<Void, Never> }
    private let lock = NSLock()
    private var time: TimeInterval = 1_000
    private var sleepers: [UUID: Sleeper] = [:]
    private var cancelled: Set<UUID> = []

    var clock: TaskPageClock {
        TaskPageClock(now: { [self] in lock.withLock { time } }, sleep: { [self] in await sleep($0) })
    }

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func advance(by seconds: TimeInterval) {
        let due = lock.withLock {
            time += seconds
            let due = sleepers.filter { $0.value.end <= time }
            for id in due.keys { sleepers[id] = nil }
            return due.values.map(\.wake)
        }
        for wake in due { wake.resume() }
    }

    private func sleep(_ seconds: TimeInterval) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isOver = lock.withLock {
                    let end = time + seconds
                    if end <= time || cancelled.remove(id) != nil { return true }
                    sleepers[id] = Sleeper(end: end, wake: continuation)
                    return false
                }
                if isOver { continuation.resume() }
            }
        } onCancel: {
            let sleeper = lock.withLock {
                let sleeper = sleepers.removeValue(forKey: id)
                if sleeper == nil { cancelled.insert(id) }
                return sleeper
            }
            sleeper?.wake.resume()
        }
    }
}

/// Holds a command in the middle until the test lets it go on.
actor SuspendedPageCommand {
    private var continuation: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            continuation = $0
            started?.resume()
            started = nil
        }
    }

    func waitForStart() async {
        if continuation != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

/// Lets everything that is ready run, until this is true. It counts turns, not
/// time, so a slow machine changes nothing.
@MainActor
func turns(until condition: () -> Bool) async -> Bool {
    for _ in 0..<20_000 {
        if condition() { return true }
        await Task.yield()
    }
    return condition()
}
