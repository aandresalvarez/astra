import Foundation
import ASTRACore
import ASTRAModels

/// Which commands of a run may change its page.
///
/// At Ask and Custom a change of a page needs the word of the person. An agent
/// has several ways to the page: a tool, a shell, a script. Not every agent
/// asks before it uses them, and ASTRA can hear of a click when it is done. So
/// the page itself refuses each change that nobody approved.
enum TaskPageChanges: Equatable, Sendable {
    /// Auto.
    case free
    /// Only these (`BrowserChangeKey`).
    case approved(Set<String>)

    init(manifest: RunPermissionManifest?) {
        guard let manifest, ExternalActionPolicy.asksUser(for: .agentCommand, level: manifest.policyLevel) else {
            self = .free
            return
        }
        self = .approved(Self.commands(in: manifest.approvalGrants))
    }

    /// Whether the page may do this now. Reading and opening always.
    func allow(_ request: BrowserBridgeRequest) -> Bool {
        guard case .approved(let approved) = self else { return true }
        let route = ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path)
        guard let route, TaskPageActivity(route, body: request.body) == .changing else { return true }
        // What it is asked to do, and not what the caller says about it.
        return approved.contains(BrowserChangeKey.key(
            method: request.method, path: request.path, hasQuery: !request.queryItems.isEmpty, body: request.body
        ))
    }

    /// Whether the person approved exactly this click, and read the name that
    /// the page gives the control. Only then may it send, submit or delete.
    func isConfirmed(_ request: BrowserBridgeRequest) -> Bool {
        guard case .approved(let approved) = self else { return false }
        let click: String
        switch ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path) {
        case .click: click = "click"
        case .doubleClick: click = "doubleclick"
        case .clickControl: click = "clickcontrol"
        default: return false
        }
        guard let command = try? request.decodeJSON(ClickCommand.self),
              let analysis = command.analysisID, let control = command.controlID,
              BrowserControlNames.shared.canConfirm(control, of: analysis) else { return false }
        return approved.contains(Self.named(click, analysis: analysis, control: control))
    }

    /// What the word of the person adds when the question said which button it
    /// is (`TaskPageQuestion`). A question about several commands does not, and
    /// neither does one that shows the text of a shell.
    static func namedClick(in request: PermissionRequest) -> PermissionGrant? {
        guard let words = TaskPageQuestion.command(of: request), words.count > 1 else { return nil }
        let click = words[1].lowercased().filter(\.isLetter)
        guard ["click", "doubleclick", "clickcontrol"].contains(click),
              let (analysis, control) = BrowserControlNames.numbers(in: words),
              BrowserControlNames.shared.name(for: request)?.name != nil else { return nil }
        return .shellCommand(
            executable: BrowserBridgeMCPProjection.toolCommand,
            pattern: ShellCommandRiskClassifier.contentGrantPrefix + named(click, analysis: analysis, control: control)
        )
    }

    /// The key of a command has only hexadecimal digits, so none is the same.
    private static func named(_ click: String, analysis: String, control: String) -> String {
        "named-" + BrowserChangeKey.digest([click, analysis, control].map { Data($0.utf8) })
    }

    mutating func approve(_ commands: Set<String>) {
        guard case .approved(let approved) = self else { return }
        self = .approved(approved.union(commands))
    }

    static func commands(in grants: [PermissionGrant]) -> Set<String> {
        Set(grants.compactMap { grant in
            guard case .shellCommand(BrowserBridgeMCPProjection.toolCommand, let pattern) = grant,
                  ShellCommandRiskClassifier.isContentGrant(grant) else { return nil }
            return String(pattern.dropFirst(ShellCommandRiskClassifier.contentGrantPrefix.count))
        })
    }

    /// The commands of the browser in what an agent asks to do, with its
    /// browser tool or in a shell.
    static func commands(in ask: AgentInteractiveAskRequest) -> Set<String> {
        guard let command = ask.browserCommand ?? ask.commandText else { return [] }
        return commands(in: PermissionBroker.approvalGrants(for: .shell(command: command, toolName: ask.toolName)))
    }
}

extension ShelfBrowserBridgeRegistry {
    /// The page hears that a change is allowed before the agent does.
    func tellingPage(
        of run: ShelfBrowserRun, _ ask: @escaping (AgentInteractiveAskRequest) async -> InteractiveAskOutcome
    ) -> (AgentInteractiveAskRequest) async -> InteractiveAskOutcome {
        { request in
            let outcome = await ask(request)
            if outcome.isAllowed { self.approve(TaskPageChanges.commands(in: request), in: run) }
            return outcome
        }
    }
}
