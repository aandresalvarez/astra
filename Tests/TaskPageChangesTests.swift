import CryptoKit
import Foundation
import JavaScriptCore
import SwiftData
import Testing
@testable import ASTRA
import ASTRACore
import ASTRAModels

/// What an agent may do with the page of its task before the person says yes.
@Suite("Changes of a task's page")
@MainActor
struct TaskPageChangesTests {
    private static let tool = BrowserBridgeMCPProjection.providerToolPermission

    // MARK: The page refuses what nobody approved

    @Test("At Ask and Custom an unapproved change does not reach the page, and reading does", arguments: [AgentPolicyLevel.review, .custom, .locked])
    func unapproved(level: AgentPolicyLevel) {
        let changes = TaskPageChanges(manifest: Self.manifest(level: level))
        #expect(changes == .approved([]))
        for (method, path, body) in [
            ("GET", "/snapshot", ""), ("GET", "/readPage", ""), ("GET", "/health", ""),
            ("POST", "/navigate", #"{"url":"https://example.org/"}"#), ("POST", "/waitForText", #"{"text":"a"}"#),
            ("POST", "/batch", #"{"actions":[{"action":"waitText","text":"a"}]}"#)
        ] { #expect(changes.allow(Self.request(method, path, body)), "\(path)") }
        for (path, body) in [
            ("/click", "{}"), ("/fill", "{}"), ("/act", "{}"), ("/keypress", "{}"), ("/text", "{}"),
            ("/batch", #"{"actions":[{"action":"waitText","text":"a"},{"action":"click","selector":"b"}]}"#)
        ] {
            #expect(!changes.allow(Self.request("POST", path, body)), "\(path)")
        }
    }

    @Test("Auto, and a run without rules, change the page")
    func free() {
        let click = Self.request("POST", "/click", "{}")
        #expect(TaskPageChanges(manifest: Self.manifest(level: .autonomous)).allow(click))
        #expect(TaskPageChanges(manifest: nil).allow(click))
    }

    enum Way: String, CaseIterable { case claude, codex, copilot, shell }

    /// The approval is made from what the agent says, and the page gets what
    /// `astra-browser` sends. If the two do not meet, an approved change is
    /// refused for ever.
    @Test("A change that the person approved reaches the page, and no other does", arguments: Way.allCases)
    func approved(way: Way) throws {
        let texts = ["Save", "It's late", "Two  words, \"quoted\"", "C:\\files"] + ["Hello; world\nand more | than one"] + (way == .shell ? [] : ["$(date) `date`"])
        for words in [["click", "--label"], ["insert-text", "--text"], ["double-click", "--label"], ["batch", "--json"]] {
            for text in texts {
                func last(_ text: String) throws -> String {
                    guard words[0] == "batch" else { return text }
                    let steps = ["actions": [["action": "click", "label": text]]]
                    return String(decoding: try JSONSerialization.data(withJSONObject: steps), as: UTF8.self)
                }
                let words = words + [try last(text)], other = words.dropLast() + [try last("Delete")]
                let used = try Self.call(words, way: way)
                let runtime: AgentRuntimeID = switch way { case .codex: .codexCLI; case .copilot: .copilotCLI; default: .claudeCode }
                let ask = AgentRuntimePolicyGuard(manifest: Self.manifest(level: .review, runtime: runtime, shell: way == .shell))
                let violation = try #require(ask.violation(for: used), "\(words)")
                #expect(violation.requiresApproval && !violation.approvalGrants.isEmpty, "\(words)")
                let next = Self.manifest(level: .review, runtime: runtime, shell: way == .shell, grants: violation.approvalGrants)
                #expect(AgentRuntimePolicyGuard(manifest: next).violation(for: used) == nil, "\(words)")
                let unlike = try Self.call(Array(other), way: way)
                #expect(AgentRuntimePolicyGuard(manifest: next).violation(for: unlike)?.requiresApproval == true)

                let changes = TaskPageChanges(manifest: next)
                #expect(changes.allow(try .sent(words)), "\(words)")
                #expect(!changes.allow(try .sent(Array(other))))
            }
        }
    }

    /// The agent has the address of the page and its token, so it can also write
    /// a request by itself.
    @Test("What was approved is the change, and not whoever names it")
    func request() throws {
        let words = ["fill", "--label", "Note", "--text", "a"], sent = try BrowserBridgeRequest.sent(words)
        let changes = TaskPageChanges.approved(TaskPageChanges.commands(in: PermissionBroker.approvalGrants(
            for: .shell(command: "astra-browser " + words.joined(separator: " "), toolName: "Bash")
        )))
        let body = String(decoding: sent.body, as: UTF8.self), key = try Self.key(words)
        func allow(_ body: String, path: String = "/fill", query: [String: String] = [:]) -> Bool {
            changes.allow(BrowserBridgeRequest(
                method: "POST", path: path, headers: ["x-astra-browser-command": key], queryItems: query, body: Data(body.utf8)
            ))
        }
        #expect(allow(body))
        for path in ["/type", "/setValue", "/text", "/click", "/act"] { #expect(!allow(body, path: path), "\(path)") }
        #expect(!allow(#"{"actions":[\#(body.replacingOccurrences(of: "{", with: #"{"action":"fill","#))]}"#, path: "/batch"))
        for (old, new) in [
            (#""a""#, #""b""#), (#""Note""#, #""Pay""#), ("false", "true"), ("}", #","selector":"a"}"#),
            ("}", #","text":"b"}"#), ("}", "} ")
        ] {
            let other = body.replacingOccurrences(of: old, with: new)
            #expect(other != body && !allow(other), "\(other)")
        }
        #expect(!allow(body, query: ["text": "b"]) && !allow("") && !allow("{}"))
    }

    @Test("Only what the person can read is approved: not the text of a file, and no command that makes no request", arguments: [
        ["batch", "--file", "/tmp/changes.json"], ["fill", "--text", "a"], ["click", "--unknown", "a"], ["help"], []
    ])
    func noRequest(words: [String]) {
        #expect(BrowserChangeKey.key(of: words) == nil)
    }

    /// Codex runs each command inside another shell.
    @Test("An approved command in a shell reaches the page, also inside another shell")
    func wrapped() throws {
        let save = try Self.key(["click", "--label", "Save it"]), note = try Self.key(["text", "--text", "a"])
        for (command, keys) in [
            ("/bin/zsh -lc \"astra-browser click --label 'Save it'\"", [save]),
            ("astra-browser click --label 'Save it' 2>/dev/null", [save]),
            ("/opt/tools/astra-browser click --label 'Save it' && astra-browser text --text a", [save, note]),
            ("bash change-the-page.sh", []), ("astra-browser '*'", []),
            ("cat > page.sh <<EOF\nastra-browser click --label 'Save it'\nEOF", [])
        ] as [(String, Set<String>)] {
            #expect(TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: command, toolName: "Bash"))) == keys, "\(command)")
        }
    }

    /// The card shows the start of a text. What follows in it must not become an
    /// option, or another button, when the words come again without the quotes.
    @Test("An approved text stays one text", arguments: [
        ("click --label 'Cancel the order --selector #pay'", ["click", "--label", "Cancel", "the", "order", "--selector", "#pay"]),
        ("click --label \"Delete draft\"", ["click", "--label", "Delete", "draft"]),
        ("click --label Delete draft", ["click", "--label", "Delete draft"]),
        ("click --label Cancel --selector '' '#pay'", ["click", "--label", "Cancel", "--selector", "#pay"])
    ])
    func words(approved: String, sent: [String]) throws {
        for tool in ["Bash", Self.tool] {
            let keys = TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: "astra-browser " + approved, toolName: tool)))
            #expect(try keys.count == 1 && !keys.contains(Self.key(sent)))
        }
    }

    @Test("A command that differs in one sign is another one", arguments: [
        (#"fill --selector '#note' --text "Don't send""#, ["fill", "--selector", "#note", "--text", "Dont send"]),
        ("click --selector '#Review'", ["click", "--selector", "#review"]),
        ("text --text 'a  b'", ["text", "--text", "a b"]), ("text --text 'a\nb'", ["text", "--text", "a b"]),
        (#"text --text 'C:\dir'"#, ["text", "--text", "C:dir"]), ("text --text ' a'", ["text", "--text", "a"])
    ])
    func oneSign(approved: String, other: [String]) throws {
        for tool in ["Bash", Self.tool] {
            let keys = TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: "astra-browser " + approved, toolName: tool)))
            #expect(try keys.count == 1 && !keys.contains(Self.key(other)), "\(approved)")
        }
    }

    @Test("The key of a change says where each of its parts ends")
    func partEnds() {
        let all = [["a", "bc"], ["ab", "c"], ["abc"], ["a\u{1F}bc"], ["1:a2:bc"], ["a", "bc", ""], ["a", "", "bc"], ["A", "bc"]]
        #expect(Set(all.map { BrowserChangeKey.digest($0.map { Data($0.utf8) }) }).count == all.count)
    }

    @Test("The words of a command are what the shell makes of its text", arguments: [
        (#"astra-browser fill --text "C:\dir \"a\" \$5""#, [["fill", "--text", #"C:\dir "a" $5"#]]),
        ("astra-browser click \\\n  --label 'Save It' | head -5", [["click", "--label", "Save It"]]),
        ("cd /tmp && A='x y' /opt/astra-browser click --label A >/dev/null 2>&1; astra-browser click --label a", [["click", "--label", "A"], ["click", "--label", "a"]]),
        ("if astra-browser click --label OK; then echo done; fi # astra-browser click", [["click", "--label", "OK"]]),
        ("astra-browser fill --text Fix#2 --label '' &> /dev/null", [["fill", "--text", "Fix#2", "--label", ""]]),
        ("astra-browser fill --text \"$NOTE\"; astra-browser fill --text `date`; echo astra-browser click", []),
        ("astra-browser fill --text 'not closed", []), ("astra-browser fill --text <(date)", []),
        (#"astra-browser fill --text "100$ a month" --label US$"#, [["fill", "--text", "100$ a month", "--label", "US$"]]),
        (#"PATH="$PWD:$PATH" "$TOOLS/astra-browser" click --label Save"#, [["click", "--label", "Save"]]),
        ("OUT=`astra-browser click --label Save`; (astra-browser page); X=$(astra-browser trace)", [["click", "--label", "Save"], ["page"], ["trace"]]),
        (#"T="$(echo "it's")"; printf $'it\'s\n'; astra-browser click --label Save"#, [["click", "--label", "Save"]]),
        (#"OUT=`astra-browser text 'C:\\dir'`; X=`astra-browser text "\$5"`"#, [["text", #"C:\dir"#]]),
        // Words that are only text, and that no shell runs.
        (#"echo "$(echo "a; astra-browser click --label Pay; b")""#, []),
        (#"astra-browser fill --text $'it\'s; astra-browser click --label Pay; echo \'ok'"#, []),
        ("astra-browser text '5'>/dev/null", [["text", "5"]]), (#"astra-browser text "a[href$=x]""#, [])
    ] as [(String, [[String]])])
    func exactWords(text: String, commands: [[String]]) {
        #expect(BrowserShellText.exactCommands(in: text).map { Array($0.dropFirst()) } == commands, "\(text)")
    }

    @Test("A call of the browser tool with a second command in it allows neither")
    func toolWithTwoCommands() throws {
        let words = [["click", "--label", "ok"], ["click", "--label", "OK"]]
        let command = AgentRuntimePolicyGuard.browserCommand(fromInput: ["command": "click --label 'ok'; astra-browser click --label 'OK'"])
        let keys = TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: command, toolName: Self.tool)))
        #expect(try keys.isDisjoint(with: words.map(Self.key)))
    }

    @Test("An approved text of several commands lets exactly those through, and one that the shell fills in none")
    func severalCommands() throws {
        func keys(_ command: String) -> Set<String> {
            TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: command, toolName: "Bash")))
        }
        #expect(try keys("A=1 /opt/astra-browser click --label 'Save  It' && astra-browser text --text 'Don''t' | head -5")
            == [Self.key(["click", "--label", "Save  It"]), Self.key(["text", "--text", "Dont"])])
        #expect(try keys("astra-browser click --label OK; astra-browser click --label ok")
            == [Self.key(["click", "--label", "OK"]), Self.key(["click", "--label", "ok"])])
        // It still asks for each text, and the page lets nothing through.
        let filled = keys("astra-browser text --text \"$NOTE\"")
        #expect(filled.count == 1 && filled != keys("astra-browser text --text \"$OTHER\""))
        #expect(try !filled.contains(Self.key(["text", "--text", "$NOTE"])))
    }

    @Test("An approved text reaches the page, whatever signs it has", arguments: [
        ("fill --selector '#Review' --text \"Don't  send\"", ["fill", "--selector", "#Review", "--text", "Don't  send"]),
        ("text --text \"C:\\dir\"", ["text", "--text", "C:\\dir"]), ("text --text '\u{301}a'", ["text", "--text", "\u{301}a"]),
        ("text --text \"Say \\\"hi\\\"\" 2>&1", ["text", "--text", "Say \"hi\""]), ("text --text 'use 2>&1 here'", ["text", "--text", "use 2>&1 here"]),
        ("text --text 'it'\\''s late' 2>&1", ["text", "--text", "it's late"]),
        ("fill --label Note --text ''", ["fill", "--label", "Note", "--text", ""]), ("text --text 'a; b'\"'\"'c'", ["text", "--text", "a; b'c"]),
        ("text --text 'Año “2027”\nend' 2>/dev/null", ["text", "--text", "Año “2027”\nend"]), ("text --text 'a > b && c | d'", ["text", "--text", "a > b && c | d"])
    ])
    func signs(approved: String, sent: [String]) throws {
        for tool in ["Bash", "run_command"] {
            let keys = TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: "astra-browser " + approved, toolName: tool)))
            #expect(try keys == [Self.key(sent)], "\(approved)")
        }
    }

    @Test("A separator in the text of the browser is text, and everywhere else it still ends a command")
    func separators() {
        for (command, isText) in [
            ("astra-browser fill --text 'a; b'", true), ("A=1 /opt/astra-browser fill --text \"a; b\"", true),
            ("cd x && astra-browser fill --text 'a; b'", true), ("astra-browser fill --text \"a; $(rm b)\"", false),
            ("bash -c 'astra-browser; rm b'", false), ("astra-browser fill --text a; rm b", false),
            ("echo astra-browser 'a; b'", false), ("astra-browser fill --text 'a; b", false)
        ] {
            let hidden = BrowserShellText.hidingSeparators(in: command)
            #expect(hidden.contains(";") == !isText, "\(command)")
            #expect(BrowserShellText.restored(hidden) == command, "\(command)")
        }
    }

    @Test("Reading does not ask, whatever the shell of the run may do", arguments: Way.allCases.filter { $0 != .shell })
    func reads(way: Way) throws {
        let runtime: AgentRuntimeID = switch way { case .codex: .codexCLI; case .copilot: .copilotCLI; default: .claudeCode }
        for patterns in [[], ["git:*"]] {
            for level in [AgentPolicyLevel.review, .custom] {
                let rules = AgentRuntimePolicyGuard(manifest: Self.manifest(level: level, runtime: runtime, patterns: patterns))
                for words in [["read-page"], ["navigate", "https://example.org/"], ["analyze", "--query", "a"]] {
                    let used = try Self.call(words, way: way)
                    #expect(rules.violation(for: used) == nil, "\(words) \(patterns)")
                }
                let click = try Self.call(["click", "--label", "Save"], way: way)
                #expect(rules.violation(for: click)?.requiresApproval == true)
            }
        }
        // A tool of that name in a run without a page is somebody else's.
        let without = AgentRuntimePolicyGuard(manifest: Self.manifest(level: .review, runtime: runtime, hasTool: false))
        let read = try Self.call(["read-page"], way: way)
        #expect(without.violation(for: read)?.requiresApproval == false)
    }

    @Test("A rule that denies the browser holds for the tool")
    func denied() throws {
        let read = try Self.call(["read-page"], way: .claude)
        for denied in [["*"], ["astra-browser:*"]] {
            let rules = AgentRuntimePolicyGuard(manifest: Self.manifest(level: .custom, denied: denied))
            #expect(rules.violation(for: read)?.requiresApproval == false)
        }
    }

    @Test("The page of a task answers that a change needs the person, and does nothing")
    func page() async throws {
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        var done: [String] = []
        page.bridgeCommandHandlerForTesting = { done.append($0.path); return .json(["ok": true]) }
        #expect(f.pages.give(page, to: f.a))
        let run = try await f.begin(pageChanges: .approved([]))
        let ask = PageCaller(page: page, token: run.token), save = ["click", "--label", "Save"]
        #expect(await ask("GET", "/snapshot").statusCode == 200)
        let answer = try await ask(save)
        #expect(answer.statusCode == 403 && answer.error == "page_change_needs_approval")
        #expect(done == ["/snapshot"])

        // The person says yes to another one, and then to this one.
        for (label, isAllowed) in [("Delete", true), ("Save", false), ("Save", true)] {
            let input: [String: Any] = ["command": "click", "arguments": ["--label", label]]
            let asking = f.registry.tellingPage(of: run) { _ in isAllowed ? .allow : .deny(message: "no") }
            _ = await asking(AgentInteractiveAskRequest(
                requestID: "r", toolName: Self.tool, inputSummary: nil, browserCommand: AgentRuntimePolicyGuard.browserCommand(fromInput: input)
            ))
            #expect(try await ask(save).statusCode == (label == "Save" && isAllowed ? 200 : 403))
        }
        f.registry.runEnded(run)
        let next = try await f.begin(pageChanges: .approved([]))
        let again = PageCaller(page: page, token: next.token)
        #expect(try await again(save).statusCode == 403, "The next run asks again")
    }

    @Test("What a run leaves behind may do no more than the run")
    func leftovers() {
        let owner = ShelfBrowserOwner(taskID: UUID())
        func run(_ changes: TaskPageChanges) -> ShelfBrowserRun {
            ShelfBrowserRun(id: UUID(), owner: owner, runID: nil, sessionID: nil, token: nil, pageChanges: changes)
        }
        var runs = ShelfBrowserRuns()
        #expect(runs.pageChanges(of: owner) == .free, "The person's own browser")
        let asked = run(.approved(["a"])), free = run(.free)
        runs.began(asked)
        #expect(runs.pageChanges(of: owner) == .approved(["a"]))
        _ = runs.ended(asked)
        #expect(runs.pageChanges(of: owner) == .approved([]))
        #expect(runs.pageChanges(of: ShelfBrowserOwner(taskID: UUID())) == .free)
        runs.began(free)
        #expect(runs.pageChanges(of: owner) == .free)
        _ = runs.ended(free)
        #expect(runs.pageChanges(of: owner) == .free)
    }

    /// The page does not press a button that sends or deletes for an agent. The
    /// word of the person is enough when they read its real name.
    @Test("An approved click on a named button may send, and nothing else may")
    func confirmed() async throws {
        func control(_ id: String, _ label: String, type: String = "") -> [String: Any] {
            ["selector": "#\(id)", "label": label, "role": "button", "tag": "button", "type": type, "visible": true, "disabled": false, "actionable": true]
        }
        let analysis = BrowserAnalysisBuilder.build(
            snapshot: ["url": "https://example.org/", "title": "Note", "text": "", "controls": [
                control("send", "Save the note", type: "submit"), control("pay", "Pay now"), control("none", "", type: "submit"), control("next", "Next")
            ]], backend: "test", engine: "test"
        )
        BrowserControlNames.shared.remember(analysis)
        func keys(_ command: String, tool: String = Self.tool) -> Set<String> {
            TaskPageChanges.commands(in: PermissionBroker.approvalGrants(for: .shell(command: command, toolName: tool)))
        }
        func click(_ index: Int, approved: String? = nil, path: String = "/click") -> Bool {
            let id = analysis.controls[index].controlID
            let words = approved ?? "click --analysis \(analysis.analysisID) --control \(id)"
            let body = #"{"analysisID":"\#(analysis.analysisID)","controlID":"\#(id)"}"#
            return TaskPageChanges.approved(keys("astra-browser " + words)).isConfirmed(Self.request("POST", path, body))
        }
        #expect(analysis.controls.count == 4)
        #expect(click(0))
        #expect(!click(1), "Money is for the person")
        #expect(!click(2), "The person read no name")
        #expect(!click(0, approved: "click --label 'Save the note'"))
        #expect(!click(0, approved: "click --analysis \(analysis.analysisID) --control \(analysis.controls[3].controlID)"), "Another button was approved")
        #expect(!click(0, path: "/act") && !click(0, path: "/open"))

        // The agent chooses the order of the options and how it writes them.
        let (number, send) = (analysis.analysisID, analysis.controls[0].controlID)
        func asked(_ command: String, path: String = "/click", tool: String = Self.tool) -> Bool {
            TaskPageChanges.approved(keys("astra-browser " + command, tool: tool))
                .isConfirmed(Self.request("POST", path, #"{"analysisID":"\#(number)","controlID":"\#(send)"}"#))
        }
        for (names, path) in [(["click"], "/click"), (["double-click", "doubleclick", "double_click"], "/doubleClick"), (["click-control", "clickcontrol"], "/clickControl")] {
            for name in names {
                for (first, second) in [("--analysis", "--control"), ("--analysis-id", "--control-id"), ("--analysis", "--control-id"), ("--analysis-id", "--control")] {
                    #expect(asked("\(name) \(first) \(number) \(second) \(send)", path: path), "\(name) \(first) \(second)")
                    #expect(asked("\(name) \(second) \(send) \(first) \(number)", path: path), "\(name) \(second) \(first)")
                }
            }
        }
        #expect(!asked("click --control \(analysis.controls[3].controlID) --analysis \(number)"), "Another button was approved")
        #expect(!asked("click --analysis \(send) --control \(number)"), "The numbers changed places")
        #expect(!asked("double-click --control \(send) --analysis \(number)"), "One click is not two")
        #expect(asked("click --task T --analysis \(number) --control \(send)"), "The tool leaves this option out")
        #expect(asked("click --analysis \(number) --control \(send)", tool: "Bash"))

        // Each of these asks without the name of the button, or not about it alone.
        let plain = "click --analysis \(number) --control \(send)"
        for (hidden, tools) in [
            ("click --ANALYSIS \(number) --CONTROL \(send)", ["Bash", Self.tool]),
            ("click --analysis \(number) --control \(send.uppercased())", ["Bash", Self.tool]),
            ("click --analysis \(number) --\"'\"control \(send)", ["Bash", Self.tool]),
            // Only a shell takes these for two commands.
            ("\(plain) && astra-browser click --label Next", ["Bash"]), ("\(plain); rm -rf build", ["Bash"])
        ] {
            for tool in tools {
                let request = PermissionRequest.shell(command: "astra-browser " + hidden, toolName: tool)
                let title = TaskPageQuestion(request, control: BrowserControlNames.shared.name(for: request))?.title
                #expect(title?.contains("Save the note") != true, "\(hidden)")
                #expect(!asked(hidden, tool: tool), "\(hidden) \(tool)")
            }
        }
        #expect(!TaskPageChanges.free.isConfirmed(Self.request("POST", "/click", "{}")), "Auto asked nobody")

        // What reaches the page.
        let f = try TaskPageFixture()
        defer { f.close() }
        let page = f.page()
        var confirmed: [Bool] = []
        page.bridgeCommandHandlerForTesting = { _ in
            confirmed.append(BrowserDangerousActionApproval.trustedProviderApproval(nil))
            return .json(["ok": true])
        }
        #expect(f.pages.give(page, to: f.a))
        let id = analysis.controls[0].controlID, words = ["click", "--analysis", analysis.analysisID, "--control", id]
        let run = try await f.begin(pageChanges: .approved(keys("astra-browser " + words.joined(separator: " ")).union(keys("astra-browser click --label Delete"))))
        let ask = PageCaller(page: page, token: run.token)
        _ = try await ask(words)
        _ = try await ask(["click", "--label", "Delete"])
        #expect(await ask("POST", "/click", #"{"label":"Delete","allowDangerous":true}"#).statusCode == 403)
        #expect(confirmed == [true, false])
        #expect(!BrowserDangerousActionApproval.trustedProviderApproval(true))
    }

    @Test("A control in another row, or with another link, is not in the same place")
    func place() throws {
        func control(row: String, href: String = "") throws -> BrowserControl {
            try #require(BrowserAnalysisBuilder.build(snapshot: ["url": "https://example.org/", "title": "", "text": "", "controls": [
                ["selector": "tr button", "label": "Open", "tag": "button", "visible": true, "row": row, "href": href] as [String: Any]
            ]], backend: "test", engine: "test").controls.first)
        }
        let first = try control(row: "a1", href: "https://example.org/1")
        #expect(first.isInSamePlace(as: try control(row: "a1", href: "https://example.org/1")))
        #expect(!first.isInSamePlace(as: try control(row: "b2", href: "https://example.org/1")))
        #expect(!first.isInSamePlace(as: try control(row: "a1", href: "https://example.org/2")))
    }

    @Test("A row is known by all of its text")
    func rows() throws {
        #expect(BrowserAutomationScripts.snapshotScript.contains(BrowserAutomationScripts.rowScript))
        let context = try #require(JSContext())
        let whole = JSStringCreateWithCFString(BrowserAutomationScripts.snapshotScript as CFString)
        defer { JSStringRelease(whole) }
        #expect(JSCheckScriptSyntax(context.jsGlobalContextRef, whole, nil, 1, nil))
        context.evaluateScript(BrowserAutomationScripts.rowScript)
        let rowOf = try #require(context.evaluateScript("(text) => rowOf({ closest: () => text === null ? null : { textContent: text } })"))
        func row(_ text: String?) throws -> String { try #require(rowOf.call(withArguments: [text as Any? ?? NSNull()])?.toString()) }
        let long = String(repeating: "x", count: 5_000)
        #expect(try row(long + " record 1") == row(long + "\n  record 1 "))
        #expect(try row(long + " record 1") != row(long + " record 2"))
        #expect(try row("Account aaF Delete") != row("Account afa Delete"))
        #expect(try row(nil).isEmpty && row("").count == 32)
        #expect(context.exception == nil)
    }

    /// A page can have any text, and its end falls at each place of a block.
    @Test("The digest of a row is SHA-256")
    func digest() throws {
        let context = try #require(JSContext())
        context.evaluateScript(BrowserAutomationScripts.digestScript)
        let digestOf = try #require(context.evaluateScript("digestOf"))
        let signs = Array("aZ 9ñ漢🙂\u{301}\u{1}")
        for length in Array(0...140) + [1_000, 70_001] {
            let text = String((0..<length).map { signs[($0 * 7 + length) % signs.count] })
            let bytes = Data(text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] })
            let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(digestOf.call(withArguments: [text])?.toString() == expected, "\(length)")
        }
        #expect(context.exception == nil)
    }

    // MARK: The rules of a run that has a page

    @Test("A run with a page may use the browser tool, except at Locked")
    func manifestHasTheTool() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let workspace = Workspace(name: "Pages", primaryPath: "/tmp/task-page-changes")
        let with = AgentTask(title: "With a page", goal: "Summarize", workspace: workspace)
        let without = AgentTask(title: "Without", goal: "Summarize", workspace: workspace)
        for model in [with, without] { context.insert(model) }
        context.insert(workspace)
        try context.save()
        let registry = ShelfBrowserBridgeRegistry.shared
        let session = UUID()
        registry.update(
            endpoint: "http://127.0.0.1:49152", currentURL: "https://example.org", currentTitle: "Example",
            taskID: with.id, taskOwnerID: ShelfBrowserOwner(with).modelID, sessionID: session, isPresented: true
        )
        defer { registry.remove(sessionID: session) }

        for level in [AgentPolicyLevel.review, .custom, .build, .locked] {
            let rules = compile(with, level: level, context: context)
            #expect(rules.providerRender.allowedTools.contains(Self.tool) == (level != .locked), "\(level)")
            #expect(!compile(without, level: level, context: context).providerRender.allowedTools.contains(Self.tool), "\(level)")
        }
        let rules = AgentRuntimePolicyGuard(manifest: compile(with, level: .review, context: context))
        #expect(rules.violation(for: .toolUse(name: Self.tool, id: "1", input: ["command": "read-page"])) == nil)
        let click = rules.violation(for: .toolUse(name: Self.tool, id: "2", input: ["command": "click", "arguments": ["--label", "Save"]]))
        #expect(click?.requiresApproval == true)
    }

    @Test("A rule that asks before the browser asks before it reads too, once for each command", arguments: Way.allCases)
    func askRule(way: Way) throws {
        let runtime: AgentRuntimeID = switch way { case .codex: .codexCLI; case .copilot: .copilotCLI; default: .claudeCode }
        func rules(
            _ level: AgentPolicyLevel = .custom, _ asked: [String] = [], patterns: [String] = [], grants: [PermissionGrant] = []
        ) -> AgentRuntimePolicyGuard {
            AgentRuntimePolicyGuard(manifest: Self.manifest(
                level: level, runtime: runtime, shell: way == .shell, asked: asked, askedPatterns: patterns, grants: grants
            ))
        }
        let words = ["page", "--query", "a"], read = try Self.call(words, way: way)
        for (asked, patterns) in [([Self.tool], []), (["*"], []), (["Bash(astra-browser:*)"], []), ([], ["astra-browser page:*"])] {
            let violation = try #require(rules(.custom, asked, patterns: patterns).violation(for: read), "\(asked) \(patterns)")
            #expect(violation.requiresApproval && !violation.approvalGrants.isEmpty)
            let next = rules(.custom, asked, patterns: patterns, grants: violation.approvalGrants)
            #expect(next.violation(for: read) == nil, "\(asked) \(patterns)")
            #expect(next.violation(for: try Self.call(["page", "--query", "b"], way: way))?.requiresApproval == true)
        }
        // Auto asks nobody, and a rule about another command is not about this one.
        #expect(rules(.autonomous, [Self.tool]).violation(for: read) == nil)
        #expect(rules().violation(for: read) == nil && rules(patterns: ["rm:*", "astra-browser trace:*"]).violation(for: read) == nil)
        if way != .shell { #expect(rules(.custom, ["Bash(*)", "WebFetch"]).violation(for: read) == nil) }
    }

    // MARK: Claude asks before

    @Test("A read passes without a question, and a change asks with what it does")
    func liveQuestion() throws {
        func decide(_ command: String, _ arguments: [String], _ policy: PermissionPolicy = .restricted) throws -> (LiveAskDecision, String?) {
            let input: [String: Any] = ["command": command, "arguments": arguments]
            let line = try JSONSerialization.data(withJSONObject: [
                "type": "control_request", "request_id": "r", "request": ["subtype": "can_use_tool", "tool_name": Self.tool, "input": input]
            ])
            let control = try #require(ClaudeControlProtocol.controlRequest(from: String(decoding: line, as: UTF8.self)))
            let decision = AutoApprovalClassifier.decide(
                toolName: Self.tool, command: control.commandText, browserCommand: control.browserCommand,
                permissionPolicy: policy, manifest: Self.manifest(level: policy == .autonomous ? .autonomous : .review)
            )
            return (decision, control.browserCommand)
        }
        #expect(try decide("read-page", []).0 == .autoApprove)
        #expect(try decide("navigate", ["https://example.org"]).0 == .autoApprove)
        let click = try decide("click", ["--role", "button", "--name", "Save"])
        #expect(click.0 == .forwardToUser)
        #expect(click.1 == "astra-browser click '--role' 'button' '--name' 'Save'")
        #expect(try decide("click", [], .autonomous).0 == .autoApprove)
        #expect(ClaudeControlProtocol.controlRequest(from: #"{"type":"control_request","request_id":"r","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}"#)?.browserCommand == nil)
    }

    @Test("A look at the page leaves no line in the history of the task")
    func readsAreNotRecorded() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Page", goal: "Summarize", workspace: nil), run = TaskRun(task: task)
        context.insert(task)
        context.insert(run)
        try context.save()
        let pending = OrderedMainActorTaskQueue()
        let handler = AgentRuntimeWorker.interactiveAskHandler(
            runtime: .claudeCode, task: task, run: run, permissionPolicy: .restricted, manifest: Self.manifest(level: .review),
            modelContext: context, pendingEvents: pending
        )
        let before = task.events.count
        let answer = await handler(.init(requestID: "r", toolName: Self.tool, inputSummary: nil, browserCommand: "astra-browser read-page"))
        await pending.drainAll()
        #expect(answer == .allow && task.events.count == before)
    }

    @Test("Claude asks for the browser tool while the person can answer, and keeps it in sight", arguments: [true, false])
    func claudeLaunch(isLive: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("astra-task-page-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace(name: "Pages", primaryPath: folder.path)
        let task = AgentTask(title: "Page", goal: "Summarize", workspace: workspace, model: "claude-sonnet-4-6", runtime: .claudeCode)
        let registry = ShelfBrowserBridgeRegistry.shared
        let session = UUID()
        registry.update(
            endpoint: "http://127.0.0.1:49152", currentURL: "https://example.org", currentTitle: "Example",
            taskID: task.id, taskOwnerID: ShelfBrowserOwner(task).modelID, sessionID: session, isPresented: true
        )
        defer { registry.remove(sessionID: session) }

        let manifest = Self.manifest(level: .review)
        let plan = AgentRuntimeAdapterRegistry.adapter(for: .claudeCode).makeProcessLaunchPlan(context: AgentRuntimeProcessLaunchContext(
            prompt: "hello", task: task, workspacePath: folder.path, executablePath: "/bin/claude", providerHomeDirectory: "",
            permissionPolicy: .restricted, executionPolicy: .default.applyingProviderRender(manifest.providerRender),
            permissionManifest: manifest, timeoutSeconds: 30, liveApprovalsEnabled: isLive
        ))
        let tools = try #require(plan.arguments.firstIndex(of: "--tools"))
        #expect(plan.arguments[tools + 1].split(separator: ",").contains(Self.tool[...]))
        let allowed = try #require(plan.arguments.firstIndex(of: "--allowedTools"))
        let names = plan.arguments[(allowed + 1)...].prefix { !$0.hasPrefix("--") }
        #expect(names.contains("Read") && names.contains(Self.tool) == !isLive)
        // Claude reads this file too.
        let settings = try String(contentsOf: folder.appendingPathComponent(".claude/settings.local.json"), encoding: .utf8)
        #expect(settings.contains("Read(*)") && settings.contains(Self.tool) == !isLive)
    }

    // MARK: -

    /// What each agent says when it uses the browser, from a line of its stream.
    private static func call(_ words: [String], way: Way) throws -> ParsedEvent {
        let input: [String: Any] = ["command": words[0], "arguments": Array(words.dropFirst())]
        func line(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        let events: [ParsedEvent] = switch way {
        case .claude: [.toolUse(name: tool, id: "1", input: input)]
        case .codex: CodexStreamEventParser.parseAll(line: try line(["type": "item.started", "item": [
            "id": "1", "type": "mcp_tool_call", "server": "astra_browser", "tool": "browser", "arguments": input, "status": "in_progress"
        ]]))
        case .copilot: CopilotStreamEventParser.parseAll(line: try line(["type": "tool.execution_start", "data": [
            "toolCallId": "1", "toolName": "astra_browser-browser", "arguments": input
        ]]))
        case .shell: [.toolUse(name: "Bash", id: "1", input: ["command": (["astra-browser"] + words.map {
            $0.contains("'") && !$0.contains("\"") ? "\"\($0)\"" : "'\($0.replacingOccurrences(of: "'", with: "'\\''"))'"
        }).joined(separator: " ")])]
        }
        return try #require(events.first { if case .toolUse = $0 { true } else { false } })
    }

    private static func request(_ method: String, _ path: String, _ body: String) -> BrowserBridgeRequest {
        BrowserBridgeRequest(method: method, path: path, headers: [:], queryItems: [:], body: Data(body.utf8))
    }

    private static func key(_ words: [String]) throws -> String { try #require(BrowserChangeKey.key(of: words), "\(words)") }

    static func manifest(
        level: AgentPolicyLevel, runtime: AgentRuntimeID = .claudeCode, hasTool: Bool = true, shell: Bool = false,
        patterns: [String] = [], denied: [String] = [], asked: [String] = [], askedPatterns: [String] = [],
        grants: [PermissionGrant] = []
    ) -> RunPermissionManifest {
        let isAuto = level == .autonomous
        let render = ProviderPolicyRender(
            providerID: runtime, adapterVersion: 1, policyLevel: level, configOwnership: .generated,
            permissionMode: isAuto ? .autonomous : .restricted,
            // Copilot has names of its own for the tools of a server.
            allowedTools: ["Read"] + (hasTool ? [runtime == .copilotCLI ? "astra_browser(browser)" : tool] : []) + (shell ? ["Bash"] : []),
            runtimeSupportTools: [], askFirstTools: (shell ? [] : ["Bash"]) + asked, deniedTools: [],
            allowedShellPatterns: patterns, askFirstShellPatterns: askedPatterns, deniedShellPatterns: denied,
            allowedURLPatterns: [], deniedURLPatterns: [], cliArgumentsSummary: [], settingsSummary: "test", generatedConfigPreview: "",
            enforcementTiers: [.astraBrokered], diagnostics: [], usesBroadProviderPermissions: isAuto
        )
        return RunPermissionManifest(
            taskID: UUID(), runID: UUID(), phase: "run", providerID: runtime, providerVersion: nil,
            model: "claude-sonnet-4-6", policyLevel: level, policyScope: .builtInDefault, providerRender: render,
            workspacePath: "/tmp/task-page-changes", additionalPaths: [], environmentKeyNames: [], credentialLabels: [],
            approvalsGranted: [], approvalGrants: grants
        )
    }

    private func compile(_ task: AgentTask, level: AgentPolicyLevel, context: ModelContext) -> RunPermissionManifest {
        TaskPolicyStore.recordSelection(level: level, task: task, modelContext: context, source: "test")
        return AgentPolicyManifestService.compilePreflightManifest(
            task: task, runID: UUID(), runtime: .claudeCode, model: "claude-sonnet-4-6",
            workspacePath: "/tmp/task-page-changes", phase: "test", permissionPolicy: .restricted,
            executionPolicy: .default, defaultPolicyLevelRaw: AgentPolicyLevel.review.rawValue
        )
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }
}
