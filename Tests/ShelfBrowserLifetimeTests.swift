import Combine
import Foundation
import Testing
@testable import ASTRA

@Suite("Browser authority follows binding lifetime", .serialized)
@MainActor
struct ShelfBrowserLifetimeTests {
    @Test("Readiness stops immediately after cancellation or a known reservation")
    func readinessDoesNotSpinAfterCancellation() async {
        let session = ShelfBrowserSession.pageForTesting()
        defer { session.teardown() }
        // Every look at the browser republishes the address, so count looks, not
        // seconds: a busy main actor makes a look late, it never adds one. Both
        // waits also answer false when their 20 seconds run out.
        var looks = 0
        let observer = session.$currentURL.dropFirst().sink { _ in looks += 1 }
        defer { observer.cancel() }

        let wait = Task { await session.waitForControlledBrowserReady(timeoutSeconds: 20) }
        for _ in 0..<10_000 where looks == 0 { await Task.yield() }
        #expect(looks > 0)
        wait.cancel()
        let looksAtCancellation = looks
        #expect(await wait.value == false)
        #expect(looks == looksAtCancellation)

        session.controlledBrowser.reportOperationFailure(ControlledBrowserProfileLease.Failure.busy)
        let looksBeforeReservation = looks
        #expect(await session.waitForControlledBrowserReady(timeoutSeconds: 20) == false)
        // One pass looks on entry and again before it answers; a second pass looks a third time.
        #expect(looks - looksBeforeReservation <= 2)
    }

    @Test("A page revokes credentials on A to B to A")
    func pageRotation() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        let old = try await f.tasks.waitForEnvironment(f.tasks.a)
        #expect(f.pages.give(page, to: f.b))
        let current = try await f.tasks.waitForEnvironment(f.tasks.b)
        #expect(old["ASTRA_BROWSER_TOKEN"] != current["ASTRA_BROWSER_TOKEN"])
        #expect(f.tasks.environment(f.tasks.a).isEmpty)
        #expect(try await get(current, token: old["ASTRA_BROWSER_TOKEN"]).status == 403)
        #expect(try await get(current).status == 200)
        #expect(f.pages.give(page, to: f.a))
        let returned = try await f.tasks.waitForEnvironment(f.tasks.a)
        #expect(returned["ASTRA_BROWSER_TOKEN"] != old["ASTRA_BROWSER_TOKEN"])
        #expect(try await get(returned, token: current["ASTRA_BROWSER_TOKEN"]).status == 403)
    }

    @Test("An authenticated request queued before the page moved cannot execute for the new owner")
    func queuedRequest() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        #expect(f.pages.give(page, to: f.a))
        let queuedRoute = page.makeBridgeRoute()
        #expect(f.pages.give(page, to: f.b))
        let request = BrowserBridgeRequest(method: "GET", path: "/health", headers: [:], queryItems: [:], body: Data())
        let response = await queuedRoute(request)
        #expect(response.statusCode == 409 && response.error == TaskPageAnswers.pageGone)
        #expect(f.pages.give(page, to: f.a))
        #expect(await queuedRoute(request).statusCode == 409)
    }

    @Test("A real HTTP request holds its closed page until completion while another task continues")
    func closedDuringRequest() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let old = f.page(), next = f.page()
        let gate = SuspendedPageCommand()
        old.bridgeCommandHandlerForTesting = { _ in
            await gate.pause()
            return .json(["owner": "A"])
        }
        #expect(f.pages.give(old, to: f.a) && f.pages.give(next, to: f.b))
        let oldEnv = try await f.tasks.waitForEnvironment(f.tasks.a)
        let request = Task { try await get(oldEnv) }
        await gate.waitForStart()
        #expect(old.inFlightBridgeRequests == 1)
        old.teardown()
        #expect(old.inFlightBridgeRequests == 1 && f.tasks.environment(f.tasks.a).isEmpty)
        let nextEnv = try await f.tasks.waitForEnvironment(f.tasks.b)
        #expect(try await get(nextEnv).status == 200)
        #expect(try await get(nextEnv, token: oldEnv["ASTRA_BROWSER_TOKEN"]).status == 403)
        await gate.resume()
        let result = try await request.value
        #expect(result.status == 409 && result.body.contains(TaskPageAnswers.pageGone))
        #expect(old.inFlightBridgeRequests == 0 && old.bridgeEndpoint == nil)
        old.publishBridgeState() // late observation cannot resurrect retired authority
        #expect(f.tasks.environment(f.tasks.a).isEmpty)
        #expect(f.tasks.environment(f.tasks.b)["ASTRA_BROWSER_TOKEN"] == nextEnv["ASTRA_BROWSER_TOKEN"])
    }

    @Test("Queued UI work is fenced before it starts when the page closes")
    func queuedUIWork() async throws {
        let page = ShelfBrowserSession.pageForTesting()
        var executed = false
        let work = page.enqueueOwnedOperation { executed = true }
        page.teardown()
        await work.value
        #expect(!executed && page.isClosed)
        #expect(page.inFlightBridgeRequests == 0)
    }

    @Test("Stop revokes requests authenticated before MainActor admission and rotates the token")
    func stopRevokesQueuedAdmission() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let session = f.page()
        #expect(f.pages.give(session, to: f.a))
        let old = try await f.tasks.waitForEnvironment(f.tasks.a)
        let queued = session.makeBridgeRoute()
        var executed = false
        session.bridgeCommandHandlerForTesting = { _ in executed = true; return .json(["ok": true]) }
        session.stopControlledBrowser()
        let request = BrowserBridgeRequest(method: "GET", path: "/health", headers: [:], queryItems: [:], body: Data())
        #expect(await queued(request).statusCode == 409)
        #expect(!executed)
        let current = try await f.tasks.waitForEnvironment(f.tasks.a)
        #expect(current["ASTRA_BROWSER_TOKEN"] != old["ASTRA_BROWSER_TOKEN"])
        #expect(try await get(current, token: old["ASTRA_BROWSER_TOKEN"]).status == 403)
    }

    @Test("Stop cancels old commands before they can reopen Controlled Browser")
    func cancelledCommandDoesNotRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = ControlledBrowserController(profilePath: root.path)
        let f = try TaskPageFixture()
        defer { f.close() }
        let session = f.page()
        #expect(f.pages.give(session, to: f.a))
        let gate = SuspendedPageCommand()
        var sawCancellation = false
        session.bridgeCommandHandlerForTesting = { _ in
            await gate.pause()
            sawCancellation = Task.isCancelled
            await controller.launch(initialAddress: "http://127.0.0.1:1")
            return .json(["cancelled": sawCancellation])
        }
        let route = session.makeBridgeRoute()
        let request = Task { await route(BrowserBridgeRequest(method: "GET", path: "/health", headers: [:], queryItems: [:], body: Data())) }
        await gate.waitForStart()
        session.stopControlledBrowser()
        await gate.resume()
        _ = await request.value
        #expect(sawCancellation)
        #expect(controller.processID == nil && controller.runState == .idle)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    private func get(_ environment: [String: String], token: String? = nil) async throws -> (status: Int, body: String) {
        let base = try #require(environment["ASTRA_BROWSER_URL"])
        var request = URLRequest(url: try #require(URL(string: base + "/health")))
        request.timeoutInterval = 5
        request.setValue(token ?? environment["ASTRA_BROWSER_TOKEN"], forHTTPHeaderField: "X-ASTRA-Browser-Token")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (try #require((response as? HTTPURLResponse)?.statusCode), String(decoding: data, as: UTF8.self))
    }
}
