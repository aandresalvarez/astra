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

    /// What one `astra-workspace` call does in the container.
    enum ContainerCall: Equatable, Sendable {
        /// Runs the command and answers with how it ended.
        case runs(String)
        /// Starts the command as a job: the answer says only that it started.
        case startsJob(String)
        /// Runs nothing, such as reading a job.
        case runsNothing
    }

    /// The `astra-workspace` call the text is: nil when it is not exactly one
    /// call of ASTRA's own helper. Anything beside the call runs on the Mac,
    /// so the whole text is then judged as the shell command it is. So is a
    /// program of that name anywhere else, such as `./astra-workspace`: only
    /// the bare name, which the run's `PATH` finds in ASTRA's tools first, or
    /// the installed helper's own absolute path, is the relay. A call with an empty
    /// pair of quotes, an odd space or a backslash is not one either.
    static func containerCall(
        in shellCommand: String, helperPath: String = DockerWorkspaceMCPProjection.astraWorkspaceToolPath()
    ) -> ContainerCall? {
        // Checked on the text as written, before any wrapper is unwrapped or
        // trimmed: a leading U+00A0 is part of the program's name to the shell.
        guard shellCommand.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) || " \t\n".unicodeScalars.contains($0) }),
              let text = systemShellPayload(shellCommand) else { return nil }
        // The shared word splitter drops an empty argument (`--label ''`,
        // `''""`), which would shift what the options read. So a call with
        // an empty pair of quotes anywhere is judged as the host command it
        // is: asking too much, never too little. So is one with any space
        // the shell would not split on (U+00A0 and the like), and one with a
        // backslash, which the splitter and the shell do not read alike.
        guard !text.contains("''"), !text.contains("\"\""), !text.contains("\\"),
              let words = HostControlCLIRelayPolicy.shellTokens(text), let program = words.first,
              // The splitter drops quotes, and the shell expands no quoted
              // `~`, so a path spelled with one is never taken as the helper.
              program == WorkspaceToolCLI.commandName || program == helperPath,
              let command = try? WorkspaceToolCLI.parse(Array(words.dropFirst())) else { return nil }
        switch command {
        case .exec(let command, _): return .runs(command)
        case .jobStart(let command, _, _, _): return .startsJob(command)
        case .jobStatus, .jobTail, .jobWait, .jobCancel, .help: return .runsNothing
        }
    }

    /// The launchers a relay call may be wrapped in (`bash -lc '…'`): the
    /// system's own shells, by bare name or in `/bin` and `/usr/bin`.
    private static let systemShells: Set<String> = Set(["sh", "bash", "zsh"].flatMap { [$0, "/bin/" + $0, "/usr/bin/" + $0] })

    /// The text inside any `-lc` wrappers, or nil when a wrapper is not a
    /// system shell (`./bash -lc …` runs a program in the checkout).
    private static func systemShellPayload(_ shellCommand: String) -> String? {
        let semantic = ProviderToolSemantics.semanticShellCommand(shellCommand)
        var layer = shellCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<4 where layer != semantic {
            guard let marker = layer.range(of: " -lc "),
                  systemShells.contains(String(layer[..<marker.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
            else { return nil }
            layer = String(layer[marker.upperBound...].dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return layer == semantic ? semantic : nil
    }

    /// The command the call runs in the container, now or as a job; empty
    /// for a call that runs nothing.
    static func containerCommand(
        in shellCommand: String, helperPath: String = DockerWorkspaceMCPProjection.astraWorkspaceToolPath()
    ) -> String? {
        switch containerCall(in: shellCommand, helperPath: helperPath) {
        case .runs(let command), .startsJob(let command): return command
        case .runsNothing: return ""
        case nil: return nil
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
