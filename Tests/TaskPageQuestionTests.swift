import Foundation
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

/// The person reads what is clicked or written, and not a command.
@Suite("The question before a change of a page")
struct TaskPageQuestionTests {
    private static let tool = BrowserBridgeMCPProjection.providerToolPermission

    @Test("The question says what changes and where", arguments: [
        (["click", "--label", "Save"], "Click “Save” on the page?"),
        (["click", "--role", "button", "--name", "Save all"], "Click “Save all” on the page?"),
        (["click", "--selector", "#save"], "Click “#save” on the page?"),
        (["click", "--x", "0.5", "--y", "0.5"], "Click at 0.5, 0.5 on the page?"),
        (["click-control", "Save"], "Click “Save” on the page?"),
        (["act", "--find", "Note", "--set", "North", "--click", "Save"], "Write “North” and click “Save” on the page?"),
        (["keypress", "Enter"], "Press Enter on the page?"),
        (["fill", "--label", "Note", "--text", "It's late; go"], "Write “It's late; go” in “Note” on the page?"),
        (["set-value", "--selector", "#day", "--text", "05/07/2026"], "Write “05/07/2026” in “#day” on the page?"),
        (["insert-text", "Two\nlines"], "Write “Two lines” on the page?"),
        (["replace-text", "--find", "a b", "--with", "c"], "Replace “a b” with “c” on the page?"),
        (["keypress", "--key", "h", "--mod", "command", "--mod", "shift"], "Press command-shift-h on the page?"),
        (["google-docs-replace-document", "--text", "New"], "Replace all the text on the page?"),
        (["batch", "{\"actions\":[]}"], "Make several changes on the page?"), (["something-new"], "Change the page?")
    ] as [([String], String)])
    func title(words: [String], title: String) throws {
        let command = AgentRuntimePolicyGuard.browserCommand(fromInput: ["command": words[0], "arguments": Array(words.dropFirst())])
        #expect(TaskPageQuestion(.shell(command: command, toolName: Self.tool), control: nil)?.title == title)
    }

    @Test("A question of a rule about the browser says that it reads or opens, and not that it changes", arguments: [
        (["read-page"], "Read the page?"), (["page", "--query", "a"], "Read the page?"),
        (["navigate", "https://example.org/"], "Open “https://example.org/” on the page?"),
        (["google-drive-open", "--name", "Notes"], "Open “Notes” on the page?"),
        (["open", "--analysis", "a", "--control", "c"], "Open “Order 12” on the page?")
    ] as [([String], String)])
    func rule(words: [String], title: String) throws {
        let command = AgentRuntimePolicyGuard.browserCommand(fromInput: ["command": words[0], "arguments": Array(words.dropFirst())])
        let question = try #require(TaskPageQuestion(.shell(command: command, toolName: Self.tool), control: PageControlName(name: "Order 12")))
        #expect(question.title == title && !question.isForPerson)
        #expect(!question.body.contains("change"))
    }

    @Test("The question tells two buttons with one name apart, and says which the person presses", arguments: [
        (["click", "--analysis", "a", "--control", "c"], PageControlName(name: "Open", position: "2 of 2"), "Click “Open” (2 of 2) on the page?"),
        (["click", "--analysis", "a", "--control", "c"], PageControlName(name: "Pay now", isForPerson: true), "“Pay now” is for you to press on the page"),
        (["click", "--analysis", "a", "--control", "c"], PageControlName(isForPerson: true), "A control without a name is for you to press on the page"),
        (["click", "--label", "Pay now"], PageControlName(name: "Pay now", isForPerson: true), "Click “Pay now” on the page?"),
        (["fill", "--analysis", "a", "--control", "c", "--text", "1"], PageControlName(name: "Price", isForPerson: true), "Write “1” in “Price” on the page?")
    ] as [([String], PageControlName, String)])
    func known(words: [String], control: PageControlName, title: String) throws {
        let command = AgentRuntimePolicyGuard.browserCommand(fromInput: ["command": words[0], "arguments": Array(words.dropFirst())])
        let question = try #require(TaskPageQuestion(.shell(command: command, toolName: Self.tool), control: control))
        #expect(question.title == title)
        #expect(question.body.contains("lets this change through") == title.hasSuffix("?"))
        #expect(question.isForPerson != title.hasSuffix("?"))
        #expect(question.body.contains("counts from the top") == (control.position != nil))
    }

    @Test("Buttons with one name have their order in the page, and money is for the person")
    func order() throws {
        func control(_ id: String, _ label: String, y: Double, type: String = "") -> [String: Any] {
            ["selector": "#\(id)", "label": label, "role": "button", "tag": "button", "type": type, "visible": true, "disabled": false,
             "bounds": ["centerX": 10, "centerY": y]]
        }
        let analysis = BrowserAnalysisBuilder.build(
            snapshot: ["url": "https://example.org/", "title": "Orders", "text": "", "controls": [
                control("b", "Open", y: 90), control("a", "Open", y: 40), control("pay", "Pay now", y: 10), control("send", "Send", y: 20, type: "submit")
            ]], backend: "test", engine: "test"
        )
        BrowserControlNames.shared.remember(analysis)
        let names = analysis.controls.map { control in
            BrowserControlNames.shared.name(for: .shell(
                command: "astra-browser click --analysis \(analysis.analysisID) --control \(control.controlID)", toolName: Self.tool
            ))
        }
        #expect(names == [
            PageControlName(name: "Open", position: "2 of 2"), PageControlName(name: "Open", position: "1 of 2"),
            PageControlName(name: "Pay now", isForPerson: true), PageControlName(name: "Send")
        ])
    }

    @Test("A long text is cut, and other tools have their own question")
    func edges() {
        let long = TaskPageQuestion(.shell(command: "astra-browser text '\(String(repeating: "a", count: 200))'", toolName: Self.tool), control: nil)
        #expect((long?.title.count ?? 0) < 80)
        #expect(TaskPageQuestion(.shell(command: "astra-browser click --label Save", toolName: "WebFetch"), control: nil) == nil)
        #expect(TaskPageQuestion(nil, control: nil) == nil)
    }

    /// Some agents have only a shell for the page. The words are for a shell
    /// that does nothing else: every other text is shown as it is.
    @Test("A change through a shell has the same question", arguments: [
        ("astra-browser click --label Save", "Click “Save” on the page?"),
        ("astra-browser fill --label Note --text 'a; $b' 2>&1", "Write “a; $b” in “Note” on the page?"),
        ("astra-browser click --label Save && astra-browser read-page", "Click “Save” on the page?"),
        ("astra-browser fill --text a && astra-browser click --label Save", "Make several changes on the page?"),
        ("astra-browser click --label Save; rm -rf build", nil), ("astra-browser click --label \"$(rm -rf build)\"", nil),
        ("astra-browser click --label $NAME", nil), ("astra-browser click --label Save > ~/.zshrc", nil),
        ("./astra-browser click --label Save", nil), ("astra-browser read-page", nil), ("ls", nil),
        ("astra-browser navigate https://example.org && astra-browser click --label Save", nil),
        ("astra-browser click --label Cancel --selector '' '#pay'", "Click “Cancel” on the page?"),
        ("astra-browser click --task Cancel --label Pay", "Click “Pay” on the page?"),
        ("astra-browser click --label Save <((id))", nil), ("astra-browser click --label \"Say \\\"hi\\\"\"", "Click “Say \"hi\"” on the page?")
    ] as [(String, String?)])
    func shell(command: String, title: String?) {
        for tool in ["Bash", "run_command"] {
            #expect(TaskPageQuestion(.shell(command: command, toolName: tool), control: nil)?.title == title)
        }
    }

    /// The page looks at the number first, then at the selector and the point,
    /// and at a label only without them.
    @Test("What the agent says beside the real target is not in the question", arguments: [
        (["click", "--selector", "#remove-all", "--label", "Cancel"], "Click “#remove-all” on the page?"),
        (["click", "--x", "10", "--y", "20", "--label", "Cancel"], "Click at 10.0, 20.0 on the page?"),
        (["click", "--analysis", "a", "--control", "c", "--label", "Cancel"], "Click a control without a name on the page?"),
        (["click", "--label", "Cancel” on the page?\u{202E}\u{200B} no"], "Click “Cancel\" on the page? no” on the page?")
    ] as [([String], String)])
    func misleading(words: [String], title: String) {
        let command = AgentRuntimePolicyGuard.browserCommand(fromInput: ["command": words[0], "arguments": Array(words.dropFirst())])
        #expect(TaskPageQuestion(.shell(command: command, toolName: Self.tool), control: nil)?.title == title)
    }

    /// The number of a button means nothing to the person, and the page can be
    /// another one when the question is read later.
    @Test("The question keeps the name of a control that the command has only as a number")
    @MainActor
    func names() throws {
        let snapshot: [String: Any] = [
            "url": "https://example.org/", "title": "Deliveries", "text": "",
            "controls": [["selector": "#save", "label": "Save", "role": "button", "tag": "button", "type": "", "visible": true, "disabled": false]]
        ]
        let analysis = BrowserAnalysisBuilder.build(snapshot: snapshot, backend: "embedded WebKit", engine: "embedded")
        let control = try #require(analysis.controls.first)
        BrowserControlNames.shared.remember(analysis)
        let request = PermissionRequest.shell(
            command: "astra-browser click '--analysis' '\(analysis.analysisID)' '--control' '\(control.controlID)'", toolName: Self.tool
        )
        let payload = PermissionBroker.approvalPayloadString(
            providerID: .claudeCode, request: request, reason: "Because.", grants: PermissionBroker.approvalGrants(for: request)
        )
        let saved = TaskPermissionContinuation.attach(payload, continuation: .init(runID: UUID(), sourceEventID: nil, originalUserRequest: "Save", mode: .live))
        let card = RuntimePermissionDecisionPresentation(payload: saved)
        #expect(card.title == "Click “Save” on the page?")
        #expect(card.compactAuditSummary == card.title && card.commandPreview?.contains(control.controlID) == true)
        let inShell = "astra-browser click --analysis \(analysis.analysisID) --control \(control.controlID)"
        #expect(BrowserControlNames.shared.name(for: .shell(command: inShell, toolName: "run_command"))?.name == "Save")
        #expect(BrowserControlNames.shared.name(for: .shell(command: "astra-browser click --analysis other --control 1", toolName: Self.tool)) == nil)
    }
}
