import Foundation
import Testing
@testable import ASTRA

/// Answers the requests of a check in the place of the network.
private final class MCPServerWebStub: URLProtocol {
    struct Seen: Sendable {
        let method: String
        let headers: [String: String]
        let body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]

    /// Each test has its own path: they may run at the same time.
    static func requests(_ path: String) -> [Seen] { lock.withLock { seen[path] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "mcp.example.org" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.body(of: request)
        let method = request.httpMethod ?? ""
        Self.lock.withLock {
            Self.seen[url.path, default: []].append(Seen(method: method, headers: request.allHTTPHeaderFields ?? [:], body: body))
        }
        switch url.path {
        case "/signin": answer(401, "")
        case "/page": answer(200, "<html></html>", type: "text/html")
        case "/broken": answer(503, "")
        case "/silent": return
        case "/offline": client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        default:
            if method == "DELETE" { return answer(200, "") }
            guard body.contains("\"id\"") else { return answer(202, "") }
            answer(url.path, body)
        }
    }

    private func answer(_ path: String, _ body: String) {
        let isFirst = body.contains("\"initialize\"")
        let message = isFirst
            ? #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","serverInfo":{"name":"web notes"}}}"#
            : #"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"look","title":"Look up"}]}}"#
        let headers = isFirst ? ["Mcp-Session-Id": "session-1"] : [:]
        guard path == "/events" else { return answer(200, message, headers: headers) }
        let note = #"{"jsonrpc":"2.0","method":"notifications/message"}"#
        answer(200, ": hello\r\n\r\ndata: \(note)\r\n\r\nevent: message\r\ndata: \(message)\r\n\r\n", type: "text/event-stream", headers: headers)
    }

    private func answer(_ status: Int, _ body: String, type: String = "application/json", headers: [String: String] = [:]) {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: headers.merging(["Content-Type": type]) { first, _ in first }
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func body(of request: URLRequest) -> String {
        if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var part = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&part, maxLength: part.count)
            guard count > 0 else { break }
            data.append(part, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

@Suite("The check of an MCP server with an address")
struct MCPServerWebTests {
    private func run(_ path: String, limit: TimeInterval = 30) async -> MCPServerCheckResult {
        let check = MCPServerCheck(timeToCall: limit, webConfiguration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MCPServerWebStub.self]
            return configuration
        })
        return await check.run("https://mcp.example.org\(path)")
    }

    @Test("Reads an answer in one piece and as events", arguments: ["/json", "/events"])
    func works(_ path: String) async throws {
        guard case .works(let finding) = await run(path) else {
            Issue.record("It does not work")
            return
        }
        #expect(finding.name == "web notes" && finding.tools == ["Look up"])
        #expect(finding.server.url?.path == path)

        let posts = MCPServerWebStub.requests(path).filter { $0.method == "POST" }
        #expect(posts.count == 3 && posts[0].headers["Mcp-Session-Id"] == nil)
        #expect(posts.dropFirst().allSatisfy {
            $0.headers["Mcp-Session-Id"] == "session-1" && $0.headers["MCP-Protocol-Version"] == "2025-03-26"
        })
        #expect(!posts.contains { $0.body.contains("tools/call") || $0.headers["Authorization"] != nil })
    }

    @Test("One that wants a sign-in first says so")
    func signIn() async {
        guard case .needsSignIn(let server, nil) = await run("/signin") else {
            Issue.record("It does not ask")
            return
        }
        #expect(server.url?.absoluteString == "https://mcp.example.org/signin")
    }

    @Test("Why it did not work is said in a sentence", arguments: [
        ("/page", "This is not an MCP server."), ("/broken", "The server answered with an error (HTTP 503)."),
        ("/offline", "This Mac is not connected to the internet.")
    ])
    func failures(_ path: String, _ sentence: String) async {
        #expect(await run(path) == .failed(sentence))
    }

    @Test("One that never answers is given up")
    func silent() async {
        #expect(await run("/silent", limit: 1) == .failed("The server did not answer in time."))
    }
}
