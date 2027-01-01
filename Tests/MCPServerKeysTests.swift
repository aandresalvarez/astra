import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// Made up, all of them.
enum MCPServerKeyExamples {
    static let commandsWithKey: [[String]] = [
        ["mcp-remote", "https://mcp.example.org", "--header", "Authorization: Bearer example-value-1"],
        ["--header", "Authorization:Bearer example-value-1"],
        ["--header", "Authorization:Bearer", "example-value-1"],
        ["--header", "\"Authorization:", "Bearer", "examplevalue12345\""],
        ["--header", "Authorization: Basic ZXhhbXBsZTpleGFtcGxl="],
        ["-H", "X-API-Key: example-value"],
        ["--header=X-Auth-Token: example-value"],
        ["Bearer examplevalue12345"],
        ["--api-key", "example-value"], ["--api-key=example-value"], ["--apiKey", "example-value"], ["--apikey=example-value"],
        ["--token", "example-value"], ["--access-token=example-value"], ["--password", "hunter22"], ["--client-secret", "example-value"],
        ["run", "-e", "API_TOKEN=example-value", "example/notes"], ["-eGITHUB_TOKEN=example-value"], ["GITHUBTOKEN=example-value"],
        ["--env", "NOTES_KEY=example-value"], ["env", "SERVICE_PRIVATE_KEY=example-value", "npx"],
        ["--key", "a1b2c3d4e5f6a7b8"], ["--auth", "ada:example-value"], ["--pat", "a1b2c3d4e5f6a7b8"],
        ["postgresql://ada:example-value@db.example.org/notes"], ["--db=postgresql://ada:example-value@db.example.org/notes"],
        ["https://mcp.example.org/mcp?api_key=example-value"],
        ["{\"token\":\"example-value\"}"], ["{\"headers\":{\"Authorization\":\"Bearer examplevalue12345\"}}"],
        ["--anything", "ghp_exampleexampleexample1234"], ["sk-example1234567890ABCDEF"]
    ]

    static let commandsWithoutKey: [[String]] = [
        [], ["-y", "@example/notes-mcp@1.2.0"], ["--port", "8080"], ["--port=8080"], ["--tokenizer", "fast"], ["--tokenizer=cl100k_base"],
        ["-y", "@example/token-counter-mcp@2.0.0"], ["token-mcp==1.2.0"], ["design-tokens-mcp"], ["example/token-tool:latest"],
        ["token-tool:latest"], ["sk-learning-server"], ["sk-learn-tools-and-models"], ["--max-tokens", "4096"], ["--token-limit", "4096"],
        ["--max-token=4096"], ["--stop-token", "example"], ["--author", "ada-example"], ["--authority", "https://login.example.org"],
        ["--api-key", "${API_KEY}"], ["--api-key=$API_KEY"], ["-e", "API_KEY=${API_KEY}"], ["-e", "API_TOKEN", "example/notes"],
        ["--header", "Authorization:${AUTH_HEADER}"], ["--header", "Authorization: Bearer ${AUTH_TOKEN}"],
        ["--header", "Accept: application/json"], ["--api-key", "<your key>"], ["--token={{token}}"],
        ["--token-file", "/example/token"], ["--password", "~/secrets/notes.txt"], ["--key", "/etc/ssl/notes.pem"], ["--api-key-file=key"],
        ["--auth", "none"], ["--auth", "oauth"], ["--auth-mode=required"], ["--no-auth", "example"], ["--use-token", "example"],
        ["--sort-key", "created-at"], ["--project-key", "NOTES"], ["--key", "name"], ["--public-key", "a1b2c3d4e5f6a7b8"],
        ["--password", "--verbose"], ["--token", "https://login.example.org/token"],
        ["postgresql://ada@db.example.org/notes"], ["ssh://git@example.org/notes.git"], ["git+https://git@example.org/notes.git"],
        ["https://mcp.example.org/mcp?project=notes&page_token=2"], ["{\"port\":8080,\"token\":\"\"}"], ["{not json"],
        ["example/notes@sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"], ["C:\\notes"], ["--filter", "a=b"]
    ]

    static let addressesWithKey = [
        "https://mcp.example.org/mcp?api_key=example-value", "https://mcp.example.org/mcp?project=1&token=example-value",
        "https://mcp.example.org/mcp?apiKey=example-value", "https://mcp.example.org/mcp?key=a1b2c3d4e5f6a7b8",
        "https://mcp.example.org/mcp#access_token=example-value", "https://ada:example@mcp.example.org/mcp",
        "https://examplevalue@mcp.example.org/mcp", "https://mcp.example.org/ghp_exampleexampleexample1234/mcp"
    ]

    static let addressesWithoutKey = [
        "https://mcp.example.org/mcp", "https://mcp.example.org/token/mcp", "https://tokens.example.org/mcp",
        "https://mcp.example.org/mcp?project=notes", "https://mcp.example.org/mcp?key=name", "https://mcp.example.org/mcp?api_key=${API_KEY}",
        "https://mcp.example.org/mcp?auth=oauth", "https://mcp.example.org/mcp?tokenizer=fast", "http://localhost:8080/mcp#tools"
    ]
}

@Suite("A key that is written where ASTRA would save it as plain text")
struct MCPServerKeysTests {
    private typealias Examples = MCPServerKeyExamples

    @Test("Is found in the arguments of a program", arguments: Examples.commandsWithKey)
    func inArguments(_ arguments: [String]) {
        #expect(MCPServerKeys.isIn(arguments: arguments))
    }

    @Test("Ordinary arguments and references are no keys", arguments: Examples.commandsWithoutKey)
    func ordinaryArguments(_ arguments: [String]) {
        #expect(!MCPServerKeys.isIn(arguments: arguments))
    }

    @Test("Is found in an address", arguments: Examples.addressesWithKey)
    func inAddress(_ address: String) {
        #expect(MCPServerKeys.isIn(address: address))
    }

    @Test("An ordinary address has none", arguments: Examples.addressesWithoutKey)
    func ordinaryAddress(_ address: String) {
        #expect(!MCPServerKeys.isIn(address: address))
    }

    private func problem(_ input: String) -> MCPServerProblem? {
        do {
            _ = try MCPServerReading.server(from: input)
            return nil
        } catch { return error as? MCPServerProblem }
    }

    @Test("A server with a key in it is refused before anything runs, and the key is not repeated")
    func refused() {
        let command = #"{"mcpServers":{"notes":{"command":"npx","args":["-y","notes-mcp","--api-key","example-value"]}}}"#
        let address = #"{"mcpServers":{"notes":{"url":"https://mcp.example.org/mcp?api_key=example-value"}}}"#
        #expect(problem("npx -y notes-mcp --api-key example-value") == .keyInCommand && problem(command) == .keyInCommand)
        #expect(problem("https://mcp.example.org/mcp?api_key=example-value") == .keyInAddress && problem(address) == .keyInAddress)
        #expect(problem("https://ada:example-value@mcp.example.org/mcp") == .keyInAddress)
        for problem in [MCPServerProblem.keyInCommand, .keyInAddress, .headers] {
            #expect(!problem.sentence.contains("example-value") && problem.sentence.hasSuffix("."))
        }
    }

    @Test("The place for a key, “env”, is no reason to refuse")
    func environment() throws {
        let json = #"{"mcpServers":{"notes":{"command":"npx","args":["-y","notes-mcp@1.0.0"],"env":{"NOTES_KEY":"example-value"}}}}"#
        #expect(try MCPServerReading.server(from: json).environmentKeys == ["NOTES_KEY"])
    }

    @Test("Headers would be gone without a word, so somebody says it", arguments: [
        (#"{"mcpServers":{"notes":{"url":"https://mcp.example.org/mcp","headers":{"X-Team":"notes"}}}}"#, true),
        (#"{"mcpServers":{"notes":{"url":"https://mcp.example.org/mcp","headers":{"Authorization":"Bearer ${TOKEN}"}}}}"#, true),
        (#"{"mcpServers":{"notes":{"url":"https://mcp.example.org/mcp","headers":{}}}}"#, false),
        (#"{"mcpServers":{"notes":{"url":"https://mcp.example.org/mcp"}}}"#, false)
    ])
    func headers(_ json: String, _ isRefused: Bool) {
        #expect((problem(json) == .headers) == isRefused)
    }
}
