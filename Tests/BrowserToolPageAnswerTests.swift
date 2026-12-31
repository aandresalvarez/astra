import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// What the agent reads from `astra-browser` when it has no page any more.
@Suite("Answers about the page of a task")
@MainActor
struct BrowserToolPageAnswerTests {
    private func run(_ arguments: [String], address: String?, isPage: Bool = true) async throws -> (code: RunResult.Outcome, object: [String: Any]) {
        let tool = try BuiltProductLocator.requiredExecutablePath(named: "astra-browser")
        var environment = address.map { ["ASTRA_BROWSER_URL": $0, "ASTRA_BROWSER_TOKEN": "page"] } ?? [:]
        if isPage { environment[ShelfBrowserBridgeRegistry.pageVariable] = "1" }
        let result = await ProcessBinaryRunner().run(path: tool, args: arguments, timeout: 120, environment: environment)
        let object = try JSONSerialization.jsonObject(with: Data(result.stderr.utf8)) as? [String: Any]
        return (result.outcome, try #require(object))
    }

    @Test("Nobody answers at the address of a page that is private or closed")
    func pageGone() async throws {
        // No service listens on the first port.
        let answer = try await run(["snapshot"], address: "http://127.0.0.1:1")
        #expect(answer.code == .exited(code: 1))
        #expect(answer.object["ok"] as? Bool == false && answer.object["error"] as? String == TaskPageAnswers.pageGone)
        #expect(answer.object["message"] as? String == TaskPageAnswers.pageGoneMessage)
        // The browser of a task was not taken by anybody. It only does not answer.
        let old = try await run(["snapshot"], address: "http://127.0.0.1:1", isPage: false)
        #expect(old.object["ok"] as? Bool == false && old.object["error"] as? String != TaskPageAnswers.pageGone)
        #expect(old.object["message"] == nil)
    }

    @Test("What ASTRA says about the page arrives as it is, and another error as before")
    func passedOn() async throws {
        let server = PageAnswerServer { $0.path == "/snapshot" ? TaskPageAnswers.held(.signIn) : .json(["ok": false, "error": "other"], statusCode: 409) }
        defer { server.stop() }
        let address = try await server.address()
        let held = try await run(["snapshot"], address: address).object
        #expect(held["error"] as? String == "sign_in_needed" && held["message"] as? String == TaskPageHold.signIn.message)
        let other = try await run(["analyze"], address: address).object
        #expect((other["error"] as? String)?.contains("\"other\"") == true)
    }

    @Test("Without an address the tool says how a task gets a page, in both navigations")
    func noAddress() async throws {
        let message = try #require(try await run(["snapshot"], address: nil).object["error"] as? String)
        #expect(message.contains("let this task use it") && message.contains("Agent control"))
    }

    @Test("A request whose caller hangs up is cancelled where requests can wait")
    func abandonedRequest() async throws {
        let command = SuspendedPageCommand(), seen = Seen()
        let server = PageAnswerServer { _ in
            await command.pause()
            await seen.set(Task.isCancelled)
            return .json(["ok": true])
        }
        defer { server.stop() }
        let address = try await server.address()
        let url = try #require(URL(string: address + "/snapshot"))
        let caller = Task {
            var request = URLRequest(url: url)
            request.setValue("Bearer page", forHTTPHeaderField: "Authorization")
            _ = try await URLSession.shared.data(for: request)
        }
        await command.waitForStart()
        caller.cancel()
        _ = await caller.result
        // The listener hears of it a moment later.
        for _ in 0..<500 where await server.cancelled.value != true { try await Task.sleep(for: .milliseconds(10)) }
        await command.resume()
        for _ in 0..<500 where await seen.value == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await seen.value == true)
    }
}

private actor Seen {
    var value: Bool?
    func set(_ value: Bool) { self.value = value }
}

/// A bridge that answers what the test says.
private final class PageAnswerServer: Sendable {
    private let server: BrowserBridgeServer
    private let endpoint: Endpoint
    let cancelled: Seen

    private actor Endpoint {
        var value: String?
        func set(_ value: String?) { self.value = value }
    }

    init(_ answer: @escaping @Sendable (BrowserBridgeRequest) async -> BrowserBridgeResponse) {
        let endpoint = Endpoint(), cancelled = Seen()
        self.endpoint = endpoint
        self.cancelled = cancelled
        server = BrowserBridgeServer(requiredAccessToken: "page", cancelsAbandonedRequests: true, route: { request in
            await withTaskCancellationHandler { await answer(request) } onCancel: { Task { await cancelled.set(true) } }
        }, onEndpointChanged: { value in Task { await endpoint.set(value) } })
        server.start()
    }

    func address() async throws -> String {
        for _ in 0..<500 {
            if let value = await endpoint.value { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw BrowserOwnerTestFailure.timeout
    }

    func stop() { server.stop() }
}
