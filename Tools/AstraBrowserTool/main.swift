import Darwin
import Foundation
import ASTRACore

@main
struct AstraBrowserTool {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == "mcp" {
                await runMCPServer()
                return
            }
            let result = try await run(arguments: arguments)
            print(result)
        } catch {
            let answer = (error as? PageAnswer)?.json ?? errorJSON(error.localizedDescription)
            fputs(answer + "\n", stderr)
            Darwin.exit(1)
        }
    }

    static func run(arguments: [String]) async throws -> String {
        let request = try BrowserToolRequest.make(for: arguments) { try? String(contentsOfFile: $0, encoding: .utf8) }
        guard let request else { return usageJSON() }
        return try await send(request, to: browserEndpoint())
    }

    private static func runMCPServer() async {
        let server = BrowserMCPServer(executor: BrowserToolMCPExecutor())
        while let line = readLine() {
            if let response = await server.handleLine(line) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
            }
        }
    }

    private static func browserEndpoint() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["ASTRA_BROWSER_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw) else {
            throw ToolError("ASTRA_BROWSER_URL is not set, so this task cannot use ASTRA's browser now. Ask the person to open the page in the shelf and let this task use it.")
        }
        return url
    }

    /// The person gave this task one page. They can take it over for a while, or
    /// take it back.
    private static let hasPage = ProcessInfo.processInfo.environment["ASTRA_BROWSER_PAGE"] == "1"

    private static func send(_ command: BrowserToolRequest, to endpoint: URL) async throws -> String {
        var components = URLComponents(
            url: endpoint.appendingPathComponent(command.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), resolvingAgainstBaseURL: false
        )
        if !command.queryItems.isEmpty {
            components?.queryItems = command.queryItems
        }
        guard let url = components?.url else {
            throw ToolError("invalid bridge URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = command.method
        // A command waits up to 40 seconds while the person uses the page, and
        // then it runs. Its answer must arrive before this ends.
        request.timeoutInterval = hasPage ? 110 : 35
        if let token = ProcessInfo.processInfo.environment["ASTRA_BROWSER_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let debugCapture = ProcessInfo.processInfo.environment["ASTRA_BROWSER_DEBUG_CAPTURE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !debugCapture.isEmpty {
            request.setValue(debugCapture, forHTTPHeaderField: "X-ASTRA-Browser-Debug-Capture")
        }
        if let requiredEngine = ProcessInfo.processInfo.environment["ASTRA_BROWSER_REQUIRED_ENGINE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requiredEngine.isEmpty {
            request.setValue(requiredEngine, forHTTPHeaderField: "X-ASTRA-Browser-Required-Engine")
        }
        if let body = command.body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where hasPage && [.cannotConnectToHost, .networkConnectionLost].contains(error.code) {
            // Nobody listens for a page that is private or closed.
            throw PageAnswer.gone
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""
        guard (200..<300).contains(status) else {
            if let answer = PageAnswer(body: data) { throw answer }
            throw ToolError(body.isEmpty ? "bridge returned HTTP \(status)" : body)
        }
        return body
    }

    private static func usageJSON() -> String {
        let usage: [String: Any] = [
                "ok": true,
                "usage": [
                "astra-browser health",
                "astra-browser analyze [--v2|--version v1|v2|--analysis-version v1|v2] [--query text] [--full] [--debug] [--limit n]  # --v2 overrides version flags",
                "ASTRA_BROWSER_DEBUG_CAPTURE=0 astra-browser click --role button --name Save  # suppress rich failure evidence for this command",
                "astra-browser trace [--full]",
                "astra-browser benchmark [--suite browser-v2-smoke] [--definition-only]",
                "astra-browser preflight --analysis ana_... --control ctl_... --action click",
                "astra-browser read-page [--format text|markdown|json] [--limit n] [--chunk-size chars]",
                "astra-browser page [--query text] [--limit n]",
                "astra-browser snapshot --mode summary|text|controls|full [--query text] [--limit n]",
                "astra-browser locator --role button --name Save",
                "astra-browser open --analysis ana_... --control ctl_...",
                "astra-browser double-click --analysis ana_... --control ctl_...",
                "astra-browser click --analysis ana_... --control ctl_...",
                "astra-browser click --selector '#id'",
                "astra-browser click --role button --name Save",
                "astra-browser click --x 0.5 --y 0.5",
                "astra-browser fill --analysis ana_... --control ctl_... --text 'user@example.com'",
                "astra-browser fill --label Email --text 'user@example.com'",
                "astra-browser set-value --analysis ana_... --control ctl_... --text 'replacement text'",
                "astra-browser set-value --selector '#field' --text 'replacement text'",
                "astra-browser replace-text --find 'old text' --with 'new text' [--selector '#field']",
                "astra-browser find-control --label 'Replace all'",
                "astra-browser click-control --label 'Replace all'",
                "astra-browser verify-text 'expected text' [--absent]",
                "astra-browser wait-saved --timeout 8",
                "astra-browser google-find-replace --find 'old text' --with 'new text'",
                "astra-browser google-docs-find --query 'unique phrase'",
                "astra-browser google-docs-insert --verify 'unique phrase' --text 'content to insert'",
                "astra-browser google-docs-read-visible-page [--format text|markdown|json] [--limit n] [--chunk-size chars]",
                "astra-browser google-docs-read-document",
                "astra-browser google-docs-replace-document --verify 'unique phrase' --text 'full replacement content'",
                "astra-browser google-drive-open --name 'Untitled document'",
                "astra-browser act --find 'Replace with' --set 'new text' --click 'Replace all' --wait-saved --verify 'new text'",
                "astra-browser keypress --key h --mod command --mod shift",
                "astra-browser text 'replacement text'",
                "astra-browser wait-text 'Saved' --timeout 5",
                "astra-browser batch '{\"actions\":[...]}'"
            ]
        ]
        return (try? jsonString(usage)) ?? #"{"ok":true}"#
    }

    private static func errorJSON(_ message: String) -> String {
        (try? jsonString(["ok": false, "error": message])) ?? #"{"ok":false}"#
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? #"{"ok":false}"#
    }

    /// What ASTRA says about the page itself. The agent reads the code in
    /// `error`, so it goes on as it came and not as text inside another error.
    private struct PageAnswer: LocalizedError {
        let json: String

        static let gone = PageAnswer(json: (try? jsonString([
            "ok": false, "error": "page_gone",
            "message": "This task can no longer use that page. The person closed it or made it private. Continue without it, or ask for a page."
        ])) ?? #"{"error":"page_gone","ok":false}"#)

        private init(json: String) { self.json = json }

        init?(body: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let error = object["error"] as? String,
                  ["page_gone", "page_change_needs_approval", "person_has_control", "person_had_control", "sign_in_needed"].contains(error),
                  let json = try? jsonString(object) else { return nil }
            self.json = json
        }

        var errorDescription: String? { json }
    }

    private struct ToolError: LocalizedError {
        let message: String

        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? {
            message
        }
    }
}

private final class BrowserToolMCPExecutor: BrowserMCPCommandExecutor {
    func runBrowserCommand(arguments: [String]) async throws -> String {
        try await AstraBrowserTool.run(arguments: arguments)
    }
}
