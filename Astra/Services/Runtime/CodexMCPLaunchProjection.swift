import Foundation
import ASTRACore
import ASTRAModels

struct CodexMCPLaunchProjection {
    let servers: [MCPRuntimeProjection.ResolvedServer]
    let configArguments: [String]
    /// What the agent calls to run a command in the container, for the record.
    let workspaceTool: String
    let workspaceExecutorEnvironment: [String: String]
    let hostControlEnvironment: [String: String]
    let dockerWorkspaceExecutorSupported: Bool
    let dockerWorkspaceUnsupportedDetail: String
    let hostControlPlaneSupported: Bool
    let browserBridgeMCPToolSupported: Bool

    static func resolve(
        task: AgentTask,
        workspacePath: String,
        runID: UUID?,
        executionEnvironment: WorkspaceExecutionEnvironment,
        contextText: String,
        taskEnvironment: [String: String] = [:],
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        // When the caller already ran this task through
        // AgentRuntimeLaunchRuntimeResolver.resolve(), pass its
        // TaskRuntimeRequirementSet here so the MCP server this projection
        // actually attaches reuses that single derivation instead of
        // independently re-deriving it. See
        // Tests/HostControlRequirementDerivationConsistencyTests.swift.
        runtimeRequirements: TaskRuntimeRequirementSet? = nil,
        sshRoute: RemoteWorkspaceSSHRoute? = nil,
        localDockerEndpoint: String? = nil
    ) -> CodexMCPLaunchProjection {
        // Codex takes ASTRA's servers unless the organization refuses them. Then
        // project commands use `astra-workspace`, and this offers no second way.
        let usesDockerWorkspaceExecutor = DockerWorkspaceMCPProjection.isEnabled(for: executionEnvironment)
            && AgentRuntimeCapabilityProfileService.profile(for: .codexCLI, executablePath: "").dockerWorkspaceShellRoute != .commandLine
        var browserServerProjected = false
        var servers = MCPRuntimeProjection.enabledServers(
            for: task.workspace,
            packages: CapabilityRuntimeResourceMatcher.packageDefinitions(for: task.workspace),
            approvalRecords: CapabilityApprovalStore().records()
        )
        if usesDockerWorkspaceExecutor, let workspaceServer = DockerWorkspaceMCPProjection.resolvedServer(
            task: task,
            environment: executionEnvironment,
            currentDirectory: workspacePath,
            runID: runID
        ) {
            servers.append(workspaceServer)
        }
        let hostControlEnvironment = HostControlPlaneMCPProjection.environmentVariables(
            task: task,
            environment: executionEnvironment,
            currentDirectory: workspacePath,
            runID: runID,
            taskEnvironment: taskEnvironment,
            contextText: contextText,
            precomputedRuntimeRequirements: runtimeRequirements,
            sshRoute: sshRoute
        )
        if let hostControlServer = HostControlPlaneMCPProjection.resolvedServer(
            task: task,
            environment: executionEnvironment,
            currentDirectory: workspacePath,
            runID: runID,
            taskEnvironment: taskEnvironment.merging(hostControlEnvironment) { current, _ in current },
            contextText: contextText,
            precomputedRuntimeRequirements: runtimeRequirements
        ) {
            servers.append(hostControlServer)
        }
        if let browserServer = BrowserBridgeMCPProjection.resolvedServer(
            for: task,
            contextText: contextText,
            taskEnvironment: taskEnvironment
        ) {
            servers.append(browserServer)
            browserServerProjected = true
        }

        let workspaceExecutorEnvironment = !usesDockerWorkspaceExecutor ? [:] : DockerWorkspaceMCPProjection.environmentVariables(
            task: task,
            environment: executionEnvironment,
            currentDirectory: workspacePath,
            runID: runID,
            workspaceAccess: workspaceAccess,
            localDockerEndpoint: localDockerEndpoint
        )
        // ASTRA's container settings win over the task's, as on Claude and Copilot.
        let explicitMCPEnvironment = taskEnvironment
            .merging(workspaceExecutorEnvironment) { _, projected in projected }
            .merging(hostControlEnvironment) { current, _ in current }
        let configArguments = CodexMCPConfigRenderer.configArguments(
            servers: servers,
            availableEnvironment: explicitMCPEnvironment
        )
        let dockerWorkspaceExecutorSupported = !usesDockerWorkspaceExecutor
            || configArguments.containsMCPServerConfig(for: DockerWorkspaceMCPProjection.serverID)
        let unsupportedDetail = unsupportedDockerWorkspaceDetail(
            usesDockerWorkspaceExecutor: usesDockerWorkspaceExecutor,
            configArguments: configArguments
        )
        // The offered env is not the gate - see CopilotRuntimeLaunchSupport. An
        // offered route that could not be attached is dropped silently; only a
        // required one makes the plane unsupported.
        let requiresHostControlPlane = !HostControlPlaneMCPProjection.requiredToolNames(
            task: task,
            environment: executionEnvironment,
            contextText: contextText,
            precomputedRuntimeRequirements: runtimeRequirements
        ).isEmpty
        let hostControlPlaneSupported = !requiresHostControlPlane
            || configArguments.containsMCPServerConfig(for: HostControlPlaneMCPProjection.serverID)

        return CodexMCPLaunchProjection(
            servers: servers,
            configArguments: configArguments,
            workspaceTool: !DockerWorkspaceMCPProjection.isEnabled(for: executionEnvironment) ? "none"
                : usesDockerWorkspaceExecutor ? DockerWorkspaceMCPProjection.providerToolPermission : DockerWorkspaceShellRoute.supportTool.name,
            workspaceExecutorEnvironment: workspaceExecutorEnvironment,
            hostControlEnvironment: hostControlEnvironment,
            dockerWorkspaceExecutorSupported: dockerWorkspaceExecutorSupported,
            dockerWorkspaceUnsupportedDetail: unsupportedDetail,
            hostControlPlaneSupported: hostControlPlaneSupported,
            browserBridgeMCPToolSupported: browserServerProjected
                && configArguments.containsMCPServerConfig(for: BrowserBridgeMCPProjection.serverID)
        )
    }

    private static func unsupportedDockerWorkspaceDetail(
        usesDockerWorkspaceExecutor: Bool,
        configArguments: [String]
    ) -> String {
        if !usesDockerWorkspaceExecutor { return "" }
        if configArguments.containsMCPServerConfig(for: DockerWorkspaceMCPProjection.serverID) {
            return ""
        }
        return "ASTRA could not render the Docker workspace shell MCP config for Codex CLI."
    }
}

enum CodexMCPConfigRenderer {
    static func configArguments(
        servers: [MCPRuntimeProjection.ResolvedServer],
        availableEnvironment: [String: String] = [:]
    ) -> [String] {
        let entries = servers.compactMap { configEntry(for: $0, availableEnvironment: availableEnvironment) }
        guard !entries.isEmpty else { return [] }
        return ["-c", "mcp_servers={\(entries.joined(separator: ","))}"]
    }

    private static func configEntry(
        for resolved: MCPRuntimeProjection.ResolvedServer,
        availableEnvironment: [String: String]
    ) -> String? {
        guard let resolved = RemoteMCPGatewayProjection.providerFacingResolvedServer(for: resolved) else {
            return nil
        }
        let server = resolved.server
        guard RemoteMCPGatewayProjection.missingRequiredEnvironmentKeys(
            for: server,
            availableEnvironment: availableEnvironment
        ).isEmpty else {
            return nil
        }
        guard MCPEnvironmentKeyPolicy.isValidPermissionName(server.id) else {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: [
                "source": "codex_mcp_projection",
                "result": "invalid_server_id_skipped",
                "server_id": server.id,
                "package_id": resolved.packageID
            ], level: .warning)
            return nil
        }

        var fields: [String] = []
        switch server.transport {
        case .stdio:
            guard let command = server.command?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !command.isEmpty else {
                return nil
            }
            fields.append("command=\(tomlString(command))")
            fields.append("args=\(tomlArray(server.arguments))")
        case .http, .sse:
            guard let url = server.url?.absoluteString, !url.isEmpty else { return nil }
            fields.append("url=\(tomlString(url))")
        }

        let envVars = server.environmentKeys
            .filter { resolved.permittedEnvironmentKeys.contains($0) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(isSafeEnvironmentKey)
            .filter { availableEnvironment[$0]?.isEmpty == false }
            .sorted()
        if !envVars.isEmpty {
            fields.append("env_vars=\(tomlArray(envVars))")
        }
        let enabledTools = server.allowedTools
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(MCPEnvironmentKeyPolicy.isValidPermissionName)
            .sorted()
        if !enabledTools.isEmpty {
            fields.append("enabled_tools=\(tomlArray(enabledTools))")
        }
        let disabledTools = server.excludedTools
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(MCPEnvironmentKeyPolicy.isValidPermissionName)
            .sorted()
        if !disabledTools.isEmpty {
            fields.append("disabled_tools=\(tomlArray(disabledTools))")
        }
        if server.trustLevel == .high {
            fields.append("default_tools_approval_mode=\"approve\"")
        }
        if server.id == BrowserBridgeMCPProjection.serverID {
            // Codex gives up on a tool after 60 seconds. A command waits longer
            // than that while the person uses the page.
            fields.append("tool_timeout_sec=120")
        }

        return "\(tomlString(server.id))={\(fields.joined(separator: ","))}"
    }

    private static func isSafeEnvironmentKey(_ key: String) -> Bool {
        key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
    }

    private static func tomlArray(_ values: [String]) -> String {
        "[" + values.map(tomlString).joined(separator: ",") + "]"
    }

    fileprivate static func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }
}

private extension Array where Element == String {
    func containsMCPServerConfig(for serverID: String) -> Bool {
        contains { $0.contains("\(CodexMCPConfigRenderer.tomlString(serverID))={") }
    }
}
