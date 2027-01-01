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
    /// Only these commands (`BrowserCommandKey`).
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
        return request.headerValue(BrowserCommandKey.header).map(approved.contains) ?? false
    }

    /// Whether the person approved exactly this click, and read the name that
    /// the page gives the control. Only then may it send, submit or delete.
    /// It compares what the page is asked to do and not the name of the command.
    func isConfirmed(_ request: BrowserBridgeRequest) -> Bool {
        guard case .approved(let approved) = self else { return false }
        let name: String
        switch ShelfBrowserBridgeCommandRouter.route(method: request.method, path: request.path) {
        case .click: name = "click"
        case .doubleClick: name = "double-click"
        case .clickControl: name = "click-control"
        default: return false
        }
        guard let command = try? request.decodeJSON(ClickCommand.self),
              let analysis = command.analysisID, let control = command.controlID,
              BrowserControlNames.shared.canConfirm(control, of: analysis) else { return false }
        return approved.contains(BrowserCommandKey.key(of: [name, "--analysis", analysis, "--control", control]))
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
