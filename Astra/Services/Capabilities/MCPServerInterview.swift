import Foundation

/// A way to talk with one MCP server.
protocol MCPServerLink: Sendable {
    /// Sends a request and gives back the message that answers it.
    func ask(_ request: Data, id: Int) async throws -> Data
    /// Sends a message that nobody answers.
    func tell(_ notification: Data) async throws
    /// The version of the protocol that the server chose.
    func agree(on version: String) async
}

/// What a server said, ready to be shown.
struct MCPServerAnswers: Equatable, Sendable {
    var name: String?
    var line: String?
    var tools: [String] = []
}

/// Asks a server who it is and which tools it has, whatever the way to it. It
/// starts none of them.
enum MCPServerInterview {
    static let toolLimit = 200
    static let pageLimit = 20

    static func run(on link: some MCPServerLink) async throws -> MCPServerAnswers {
        let welcome = try MCPServerMessage.result(of: await link.ask(MCPServerMessage.initialize(id: 1), id: 1))
        guard let version = welcome["protocolVersion"] as? String else { throw MCPServerProblem.notAServer }
        await link.agree(on: version)
        try await link.tell(MCPServerMessage.initialized)

        let info = welcome["serverInfo"] as? [String: Any] ?? [:]
        var answers = MCPServerAnswers(
            name: MCPServerText.oneLine(info["title"] as? String, limit: MCPServerText.nameLimit)
                ?? MCPServerText.oneLine(info["name"] as? String, limit: MCPServerText.nameLimit),
            line: MCPServerText.firstSentence(welcome["instructions"] as? String)
        )
        answers.tools = try await tools(on: link)
        return answers
    }

    private static func tools(on link: some MCPServerLink) async throws -> [String] {
        var tools: [String] = []
        var cursor: String?
        var seen = Set<String>()
        for page in 0..<pageLimit {
            let id = page + 2
            let answer = try await link.ask(MCPServerMessage.listTools(id: id, cursor: cursor), id: id)
            // A server without any tools may not know the question.
            if MCPServerMessage.isUnknownMethod(answer) { return tools }
            let result = try MCPServerMessage.result(of: answer)
            let found = result["tools"] as? [[String: Any]] ?? []
            tools += found.prefix(toolLimit - tools.count).compactMap(title)
            guard tools.count < toolLimit, let next = result["nextCursor"] as? String, !next.isEmpty,
                  seen.insert(next).inserted else { return tools }
            cursor = next
        }
        return tools
    }

    private static func title(of tool: [String: Any]) -> String? {
        let annotations = tool["annotations"] as? [String: Any]
        let names = [tool["title"], annotations?["title"], tool["name"]]
        return names.lazy.compactMap { MCPServerText.oneLine($0 as? String, limit: MCPServerText.toolLimit) }.first
    }
}

/// The messages of the protocol that a check needs, each as one line of JSON.
enum MCPServerMessage {
    static let version = "2025-06-18"

    static func initialize(id: Int) -> Data {
        request("initialize", id: id, parameters: [
            "protocolVersion": version,
            "capabilities": [String: Any](),
            "clientInfo": ["name": "ASTRA", "version": AppBuildInfo.current.version]
        ])
    }

    static let initialized = line(["jsonrpc": "2.0", "method": "notifications/initialized"])

    static func listTools(id: Int, cursor: String?) -> Data {
        request("tools/list", id: id, parameters: cursor.map { ["cursor": $0] } ?? [:])
    }

    /// Whether `message` answers the request `id`. A server also sends requests
    /// and notes of its own, with numbers of its own.
    static func isAnswer(_ message: Data, to id: Int) -> Bool {
        guard let object = object(message), object["method"] == nil,
              object["result"] != nil || object["error"] != nil else { return false }
        if let number = object["id"] as? Int { return number == id }
        return object["id"] as? String == String(id)
    }

    static func result(of message: Data) throws -> [String: Any] {
        guard let object = object(message) else { throw MCPServerProblem.notAServer }
        if let result = object["result"] as? [String: Any] { return result }
        guard let error = object["error"] as? [String: Any] else { throw MCPServerProblem.notAServer }
        let words = MCPServerText.oneLine(error["message"] as? String, limit: MCPServerText.messageLimit)
        throw words.map(MCPServerProblem.says) ?? MCPServerProblem.notAServer
    }

    static func isUnknownMethod(_ message: Data) -> Bool {
        (object(message)?["error"] as? [String: Any])?["code"] as? Int == -32601
    }

    static func object(_ message: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: message)) as? [String: Any]
    }

    private static func request(_ method: String, id: Int, parameters: [String: Any]) -> Data {
        line(["jsonrpc": "2.0", "id": id, "method": method, "params": parameters])
    }

    private static func line(_ object: [String: Any]) -> Data {
        // It is made of the values above, so it is always JSON.
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}
