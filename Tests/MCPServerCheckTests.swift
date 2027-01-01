import Darwin
import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// A small MCP server, written as a script of the shell. It notes the numbers of
/// its processes, so that a test can see that none is left.
struct MCPServerScript {
    enum Behavior: String {
        case works, pages, noise, dies, silent, child, refuses, empty
        case hints, notFound, flood, logFlood, stubbornFlood
    }

    let folder: URL
    private var script: URL { folder.appendingPathComponent("server.sh") }
    private var pids: URL { folder.appendingPathComponent("pids") }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-mcp-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(Self.source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    func command(_ behavior: Behavior) -> String { "\(script.path) \(behavior.rawValue) \(pids.path)" }

    func json(_ behavior: Behavior, key: String) -> String {
        #"{"mcpServers":{"sample":{"command":"\#(script.path)","args":["\#(behavior.rawValue)","\#(pids.path)"],"env":{"\#(key)":"not-read"}}}}"#
    }

    func started() -> [pid_t] {
        ((try? String(contentsOf: pids, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
    }

    /// Counts looks, not seconds: a process that was killed is only gone when
    /// the system has cleared it away.
    func isGone() async throws -> Bool {
        let started = started()
        guard !started.isEmpty else { return false }
        for _ in 0..<500 {
            if started.allSatisfy({ kill($0, 0) == -1 && errno == ESRCH }) { return true }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    func remove() {
        for pid in started() where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: folder)
    }

    private static let source = #"""
    #!/bin/sh
    mode="$1"
    pids="$2"
    echo $$ >> "$pids"
    case "$mode" in
      dies) echo "Error: SAMPLE_KEY is missing" >&2; exit 3;;
      silent) trap '' TERM; while :; do sleep 0.2; done;;
      child) sleep 600 & echo $! >> "$pids";;
      hints) echo "Waiting for SAMPLE_KEY" >&2; while :; do sleep 0.2; done;;
      notFound) echo "npm error code E404" >&2; echo "npm error 404 Not Found: sample" >&2; exit 1;;
      flood) exec yes;;
      logFlood) exec yes "a line of a log" 3>&1 >&2;;
      stubbornFlood) trap '' TERM; while :; do echo "a line of a log"; done;;
    esac
    while IFS= read -r line; do
      case "$line" in
        *'"initialize"'*)
          if [ "$mode" = noise ]; then
            echo "starting up"
            echo '{"level":"info"}'
            echo '{"jsonrpc":"2.0","id":1,"method":"ping"}'
          fi
          if [ "$mode" = refuses ]; then
            echo '{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Not today"}}'
          else
            echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"sample","title":"Sample notes"},"instructions":"Finds the notes of a team. Ask before you write."}}'
          fi;;
        *'"cursor":"two"'*)
          echo '{"jsonrpc":"2.0","id":3,"result":{"tools":[{"name":"third","title":"Third tool"}]}}';;
        *'"tools/list"'*)
          case "$mode" in
            pages) echo '{"jsonrpc":"2.0","id":2,"result":{"nextCursor":"two","tools":[{"name":"first"},{"name":"second","annotations":{"title":"Second tool"}}]}}';;
            empty) echo '{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Unknown"}}';;
            *) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"first"}]}}';;
          esac;;
      esac
    done
    """#
}

/// One after the other: the last one ends every server that is under check.
@Suite("The check of an MCP server that is a program", .serialized)
struct MCPServerCheckTests {
    private func check(timeToStart: TimeInterval = 60) -> MCPServerCheck {
        MCPServerCheck(
            timeToStart: timeToStart, goodbye: .init(byItself: 0.3, afterTerm: 0.3),
            environment: { ["PATH": "/usr/bin:/bin", "SAMPLE_SECRET": "stays here"] }
        )
    }

    private func finding(_ result: MCPServerCheckResult) throws -> MCPServerFinding {
        guard case .works(let finding) = result else {
            Issue.record("\(result)")
            throw MCPServerProblem.noAnswer(nil)
        }
        return finding
    }

    @Test("Says its name, what it is for and its tools, and is gone afterwards")
    func works() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        let input = script.command(.works)
        let finding = try finding(await check().run(input))
        #expect(finding.input == input && finding.name == "Sample notes")
        #expect(finding.line == "Finds the notes of a team." && finding.tools == ["first"] && !finding.needsSignIn)
        #expect(finding.server.command.map { input.hasPrefix($0) } == true && finding.server.arguments.first == "works")
        #expect(try await script.isGone())
    }

    @Test("Reads every page of the tools")
    func pages() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        #expect(try finding(await check().run(script.command(.pages))).tools == ["first", "Second tool", "Third tool"])
        #expect(try await script.isGone())
    }

    @Test("Other lines on its output do not disturb")
    func noise() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        #expect(try finding(await check().run(script.command(.noise))).tools == ["first"])
    }

    @Test("One that ends at once is quoted")
    func dies() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        let result = await check().run(script.command(.dies))
        #expect(result == .failed("The server stopped before it answered. Its last words: “Error: SAMPLE_KEY is missing”"))
        #expect(try await script.isGone())
    }

    /// The check never has the key, so nobody can tell whether the server is
    /// good. Its own words go with it, whatever they are about.
    @Test("One whose JSON names a key asks for it when it does not work", arguments: [
        (.dies, "Error: SAMPLE_KEY is missing"), (.hints, "Waiting for SAMPLE_KEY"), (.refuses, "Not today"), (.silent, nil)
    ] as [(MCPServerScript.Behavior, String?)])
    func missesKey(_ behavior: MCPServerScript.Behavior, _ words: String?) async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        // The time counts only for the two that say nothing on their output.
        let isSilent = behavior == .hints || behavior == .silent
        let result = await check(timeToStart: isSilent ? 3 : 60).run(script.json(behavior, key: "OTHER_KEY"))
        guard case .needsSignIn(let server, let lastWords) = result else {
            Issue.record("It does not ask: \(result)")
            return
        }
        #expect(server.environmentKeys == ["OTHER_KEY"] && lastWords == words)
        #expect(try await script.isGone())
    }

    @Test("A key does not help a server that nobody could get")
    func notFound() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        let result = await check().run(script.json(.notFound, key: "SAMPLE_KEY"))
        #expect(result == .failed("The server could not be started: “npm error 404 Not Found: sample”"))
    }

    @Test("One with a key that works is a server like any other")
    func worksWithKey() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        #expect(try finding(await check().run(script.json(.works, key: "SAMPLE_KEY"))).tools == ["first"])
    }

    @Test("One that writes without end is ended", arguments: [MCPServerScript.Behavior.flood, .logFlood])
    func floods(_ behavior: MCPServerScript.Behavior) async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        #expect(await check().run(script.command(behavior)) == .failed("The server sent more than ASTRA reads."))
        #expect(try await script.isGone())
    }

    @Test("Leaving the page ends one that writes without end and does not want to go")
    func cancelledFlood() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        let input = script.command(.stubbornFlood)
        let work = Task { await check().run(input) }
        for _ in 0..<500 where script.started().isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        work.cancel()
        _ = await work.value
        #expect(try await script.isGone())
    }

    @Test("One that never answers is given up, and ended although it does not want to")
    func silent() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        // Long enough that the script has noted its number.
        #expect(await check(timeToStart: 3).run(script.command(.silent)) == .failed("The server did not answer in time."))
        #expect(try await script.isGone())
    }

    @Test("What it started goes with it, although that keeps the output open")
    func child() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        #expect(try finding(await check().run(script.command(.child))).tools == ["first"])
        #expect(script.started().count == 2)
        #expect(try await script.isGone())
    }

    @Test("Leaving the page ends it")
    func cancelled() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        let input = script.command(.silent)
        let work = Task { await check().run(input) }
        for _ in 0..<500 where script.started().isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        work.cancel()
        guard case .failed = await work.value else {
            Issue.record("A stopped check gave an answer")
            return
        }
        #expect(try await script.isGone())
    }

    @Test("A refusal and a server without tools are said in a sentence")
    func refusals() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        #expect(await check().run(script.command(.refuses)) == .failed("The server answered with an error: “Not today”"))
        #expect(await check().run(script.command(.empty)) == .failed("The server answers, but it has no tools for tasks."))
    }

    @Test("Nothing starts for what is no server that ASTRA would add", arguments: [
        "", "hello | sh", "npx @example/notes-mcp; rm", "./server.sh", "http://mcp.example.org/mcp", "sh -c \"echo\"",
        "astra-program-that-nobody-has"
    ])
    func refusedInput(_ input: String) async {
        guard case .failed(let sentence) = await check().run(input) else {
            Issue.record("Taken: \(input)")
            return
        }
        #expect(sentence.hasSuffix(".") && !sentence.contains("n't"))
    }

    @Test("Two servers in one text are added one at a time")
    func twoServers() async {
        let json = #"{"mcpServers":{"a":{"url":"https://a.example.org/mcp"},"b":{"url":"https://b.example.org/mcp"}}}"#
        #expect(await check().run(json) == .failed("This text has 2 servers. Add them one at a time."))
    }

    @Test("A server gets no key of ASTRA")
    func environment() {
        let environment = MCPServerEnvironment.forServer([
            "PATH": "/bin", "HOME": "/example", "LC_ALL": "C", "https_proxy": "p", "ANTHROPIC_API_KEY": "k", "SAMPLE_SECRET": "s"
        ])
        #expect(environment.keys.sorted() == ["HOME", "LC_ALL", "PATH", "https_proxy"])
    }

    @Test("When ASTRA quits, the servers under check go too")
    func quitting() async throws {
        let script = try MCPServerScript()
        defer { script.remove() }
        let input = script.command(.silent)
        let work = Task { await check().run(input) }
        for _ in 0..<500 where script.started().isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        MCPServerProcesses.stopAll()
        #expect(try await script.isGone())
        work.cancel()
        _ = await work.value
    }
}

@Suite("What a server says about itself")
struct MCPServerTextTests {
    @Test("Becomes one line without hidden signs")
    func oneLine() {
        #expect(MCPServerText.oneLine("  A\n\tname\u{202E}\u{0} ", limit: 80) == "A name")
        #expect(MCPServerText.oneLine(" \n ", limit: 80) == nil)
        #expect(MCPServerText.oneLine(String(repeating: "a", count: 90), limit: 80)?.count == 80)
    }

    @Test("Hidden signs are gone, and what belongs to a sign stays", arguments: [
        ("Read\u{61C} this", "Read this"), ("Read\u{E0041}\u{E0042} this", "Read this"), ("Re\u{AD}ad\u{200B} this", "Read this"),
        ("Read\u{200D} this\u{200D}", "Read this"), ("Read\u{3164}\u{E0101}", "Read"),
        ("👩\u{200D}👩\u{200D}👧", "👩\u{200D}👩\u{200D}👧"), ("❤\u{FE0F}", "❤\u{FE0F}"), ("می\u{200C}خواهم", "می\u{200C}خواهم"),
        ("One\n\nTwo\u{202E}\nThree", "One\n\nTwo\nThree")
    ])
    func hiddenSigns(_ text: String, _ visible: String) {
        // As numbers: two texts can be equal and still differ in a hidden sign.
        #expect(Array(MCPServerText.visible(text).unicodeScalars) == Array(visible.unicodeScalars))
    }

    @Test("The line with which another program said that it could not get or start the server", arguments: [
        ("npm error code E404\nnpm error 404 Not Found", "npm error 404 Not Found"),
        ("sh: notes-mcp: command not found", "sh: notes-mcp: command not found"),
        ("  × No solution found:\n  ╰─▶ Because notes-mcp was not found, it cannot be used.", "Because notes-mcp was not found, it cannot be used."),
        ("Unable to find image 'example/notes' locally\ndocker: Error response from daemon: denied", "docker: Error response from daemon: denied"),
        ("Cannot connect to the Docker daemon at unix:///example.sock.", "Cannot connect to the Docker daemon at unix:///example.sock."),
        // From here on the server itself ran.
        ("npm error Lifecycle script `start` failed with error:\nnpm error code 1", nil),
        ("Unable to find image 'example/notes' locally\nStatus: Downloaded newer image for example/notes\nNo key", nil),
        ("Error: NOTES_KEY is missing", nil), ("", nil)
    ])
    func starterLine(_ output: String, _ line: String?) {
        #expect(MCPServerText.starterLine(output) == line)
    }

    @Test("Only a short first sentence is its line")
    func firstSentence() {
        #expect(MCPServerText.firstSentence("Finds notes. Ask first.") == "Finds notes.")
        #expect(MCPServerText.firstSentence("# Notes\nFinds notes.") == nil)
        #expect(MCPServerText.firstSentence(String(repeating: "word ", count: 80)) == nil)
        #expect(MCPServerText.firstSentence(nil) == nil)
    }

    @Test("The line that tells most of what a program wrote before it ended")
    func tellingLine() {
        #expect(MCPServerText.tellingLine("npm error code E404\nnpm error 404 Not Found\nnpm error A complete log of this run") == "npm error 404 Not Found")
        #expect(MCPServerText.tellingLine("\u{1B}[31mError: no key\u{1B}[0m\n    at run (a.js:1)\nNode.js v22") == "Error: no key")
        #expect(MCPServerText.tellingLine("\n---\n") == nil)
    }
}
