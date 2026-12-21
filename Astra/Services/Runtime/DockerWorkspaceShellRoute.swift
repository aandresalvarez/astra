import Foundation
import ASTRACore
import WorkspaceToolSupport

/// The one way a run's agent has into its container. MCP wherever the provider
/// takes a server from ASTRA; otherwise the same tool as a shell command.
enum DockerWorkspaceShellRoute: Equatable, Sendable {
    case mcp
    case commandLine

    static let commandLineRecord = "astra_workspace_cli_relay"

    /// How the tool shows in the policy a run records. The provider calls it
    /// through its own shell, so this is a command's name and not a tool's.
    static let supportTool = ProviderRuntimeSupportToolDescriptor(
        name: WorkspaceToolCLI.commandName,
        purpose: "Run project commands and managed jobs inside ASTRA's selected Docker workspace container, from the provider's shell.",
        allowedInputKeys: ["command"],
        deniedInputKeys: ProviderRuntimeSupportToolDescriptor.defaultDeniedActionInputKeys.filter { $0 != "command" && $0 != "cmd" },
        maxSummaryLength: 2_000
    )

    static func isCommandLine(in render: ProviderPolicyRender) -> Bool {
        render.runtimeSupportTools.contains { $0.name == supportTool.name }
    }

    /// The command an `astra-workspace` call runs in the container: nil when
    /// the text is not exactly one such call, and empty for a call that runs
    /// nothing, such as reading a job. Anything beside the call runs on the
    /// Mac, so the whole text is then judged as the shell command it is.
    static func containerCommand(in shellCommand: String) -> String? {
        let text = ProviderToolSemantics.semanticShellCommand(shellCommand)
        guard let words = HostControlCLIRelayPolicy.shellTokens(text), let program = words.first,
              (program as NSString).lastPathComponent == WorkspaceToolCLI.commandName,
              let command = try? WorkspaceToolCLI.parse(Array(words.dropFirst())) else { return nil }
        switch command {
        case .exec(let command, _), .jobStart(let command, _, _, _): return command
        case .jobStatus, .jobTail, .jobWait, .jobCancel, .help: return ""
        }
    }
}

extension AgentRuntimeCapabilityProfile {
    /// Nil when this runtime has no way into a container.
    var dockerWorkspaceShellRoute: DockerWorkspaceShellRoute? {
        if canDeliverDockerWorkspaceShellMCP { return .mcp }
        return usesDockerWorkspaceCLIRelay ? .commandLine : nil
    }
}

extension WorkspaceExecutionEnvironment {
    /// The route a run on this runtime records.
    func shellRouteRecord(for profile: AgentRuntimeCapabilityProfile) -> String {
        workspaceCommandsRunInsideContainer && profile.dockerWorkspaceShellRoute == .commandLine
            ? DockerWorkspaceShellRoute.commandLineRecord : workspaceShellRoute
    }
}
