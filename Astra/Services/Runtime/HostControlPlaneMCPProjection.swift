import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import HostControlToolSupport

enum HostControlPlaneMCPProjection {
    struct CapabilitySnapshot: Sendable {
        struct BehaviorSkill: Sendable {
            let originPackageID: String?
        }

        let enabledPackageIDs: Set<String>
        let behaviorSkills: [BehaviorSkill]
        let effectiveBehaviorInstructions: [String]
        let connectorServiceTypes: [String]
        /// The explicitly-enabled superset, used for `offeredToolNames`. The
        /// narrated fields above stay the turn-relevant subset because they
        /// answer a different question — see `requiredToolNames`.
        let reachablePackageIDs: Set<String>
        let reachableConnectorServiceTypes: [String]
        let reachableBehaviorInstructions: [String]
        let resolutionIsComplete: Bool

        init(capabilityScope: TaskCapabilityPromptScope) {
            enabledPackageIDs = Set(capabilityScope.enabledPackageIDs)
            behaviorSkills = capabilityScope.behaviorSkills.map { BehaviorSkill(originPackageID: $0.originPackageID) }
            effectiveBehaviorInstructions = capabilityScope.resolver.effectiveSnapshots.map(\.behaviorInstructions)
            connectorServiceTypes = capabilityScope.connectors.map(\.serviceType)
            reachablePackageIDs = Set(capabilityScope.reachablePackageIDs)
            reachableConnectorServiceTypes = capabilityScope.reachableConnectors.map(\.serviceType)
            reachableBehaviorInstructions = capabilityScope.reachableBehaviorInstructions
            resolutionIsComplete = true
        }

        init(
            enabledPackageIDs: Set<String>,
            behaviorSkillOriginPackageIDs: [String?],
            effectiveBehaviorInstructions: [String],
            connectorServiceTypes: [String] = [],
            reachablePackageIDs: Set<String>? = nil,
            reachableConnectorServiceTypes: [String]? = nil,
            reachableBehaviorInstructions: [String]? = nil,
            resolutionIsComplete: Bool = true
        ) {
            self.enabledPackageIDs = enabledPackageIDs
            behaviorSkills = behaviorSkillOriginPackageIDs.map { BehaviorSkill(originPackageID: $0) }
            self.effectiveBehaviorInstructions = effectiveBehaviorInstructions
            self.connectorServiceTypes = connectorServiceTypes
            self.reachablePackageIDs = reachablePackageIDs ?? enabledPackageIDs
            self.reachableConnectorServiceTypes = reachableConnectorServiceTypes ?? connectorServiceTypes
            self.reachableBehaviorInstructions = reachableBehaviorInstructions ?? effectiveBehaviorInstructions
            self.resolutionIsComplete = resolutionIsComplete
        }
    }

    static let serverID = "astra_host"
    static let toolNames = ["github", "gcloud", "bq", "ssh", "jira", "redcap", "mail", "history"]
    static let githubPackageID = "github-workflow"

    static func isEnabled(for environment: WorkspaceExecutionEnvironment) -> Bool {
        DockerWorkspaceMCPProjection.isEnabled(for: environment)
    }

    static func enabledToolNames(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        contextText: String = "",
        capabilityScope: TaskCapabilityPromptScope? = nil,
        // When the caller already ran this task through
        // AgentRuntimeLaunchRuntimeResolver.resolve() (the normal launch path),
        // pass its TaskRuntimeRequirementSet here so the actual MCP-server
        // attachment reuses that single derivation instead of independently
        // re-deriving it from a second, potentially different capability-scope
        // capture (or a different WorkspaceExecutionEnvironment snapshot). The
        // two derivations must agree — see
        // Tests/HostControlRequirementDerivationConsistencyTests.swift.
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil
    ) -> [String] {
        if let precomputedRuntimeRequirements {
            return precomputedRuntimeRequirements.offeredHostControlTools
        }
        if isEnabled(for: environment) {
            return toolNames
        }
        let scope = capabilityScope ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: contextText
        ).providerLaunch
        return offeredToolNames(capabilityScope: scope)
    }

    /// The `enabledToolNames` counterpart for the gating questions. Callers that
    /// decide whether to attach a route use `enabledToolNames`; callers that
    /// decide whether the run may proceed, which runtime it runs on, or whether
    /// native shell is withdrawn use this.
    static func requiredToolNames(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        contextText: String = "",
        capabilityScope: TaskCapabilityPromptScope? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil
    ) -> [String] {
        if let precomputedRuntimeRequirements {
            return precomputedRuntimeRequirements.hostControlTools
        }
        if isEnabled(for: environment) {
            return toolNames.filter { $0 != "history" }
        }
        let scope = capabilityScope ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: contextText
        ).providerLaunch
        return requiredToolNames(capabilityScope: scope)
    }

    /// Tools this turn cannot proceed without. A non-empty answer is a hard
    /// gate: it can reroute the run to another runtime, abort the launch when
    /// the transport cannot carry the plane, and withdraw native shell under
    /// non-autonomous policy. Because those consequences are severe, this stays
    /// keyed on what the turn is actually about.
    static func requiredToolNames(capabilityScope: TaskCapabilityPromptScope) -> [String] {
        requiredToolNames(capabilitySnapshot: CapabilitySnapshot(capabilityScope: capabilityScope))
    }

    @MainActor
    static func requiredToolNames(launchContext: AgentRuntimeProcessLaunchContext, environment: WorkspaceExecutionEnvironment) -> [String] {
        launchContext.runtimeRequirements?.hostControlTools ?? requiredToolNames(task: launchContext.task,
            environment: environment, contextText: launchContext.contextText,
            capabilityScope: launchContext.capabilityResolutionSnapshot.providerLaunch)
    }

    static func requiredToolNames(capabilitySnapshot: CapabilitySnapshot) -> [String] {
        toolNames(
            packageIDs: capabilitySnapshot.enabledPackageIDs,
            connectorServiceTypes: capabilitySnapshot.connectorServiceTypes,
            behaviorInstructions: capabilitySnapshot.effectiveBehaviorInstructions,
            capabilitySnapshot: capabilitySnapshot
        )
    }

    /// Tools to attach when the transport can carry them. Everything the user
    /// explicitly enabled is offered, so a connector stays callable through a
    /// turn whose wording never lands on its name. Offering is best-effort by
    /// construction: an offered tool the runtime cannot deliver is dropped, not
    /// a launch failure, which is what keeps this wider set from turning a
    /// quiet degradation into an outage on every turn of the task.
    static func offeredToolNames(capabilityScope: TaskCapabilityPromptScope) -> [String] {
        offeredToolNames(capabilitySnapshot: CapabilitySnapshot(capabilityScope: capabilityScope))
    }

    static func offeredToolNames(capabilitySnapshot: CapabilitySnapshot) -> [String] {
        toolNames(
            packageIDs: capabilitySnapshot.reachablePackageIDs,
            connectorServiceTypes: capabilitySnapshot.reachableConnectorServiceTypes,
            // Reachability-wide: a generic package can declare its host-control
            // dependency only in a skill's behavior text, and the narrated
            // instruction set drops that skill on any turn whose wording misses
            // it. Reading the narrated set here would make the offered tier
            // inherit exactly the word-match gate it exists to bypass.
            behaviorInstructions: capabilitySnapshot.reachableBehaviorInstructions,
            capabilitySnapshot: capabilitySnapshot
        ) + ["history"]
    }

    private static func toolNames(
        packageIDs: Set<String>,
        connectorServiceTypes: [String],
        behaviorInstructions: [String],
        capabilitySnapshot: CapabilitySnapshot
    ) -> [String] {
        var required = Set<String>()
        if githubCapabilityIsInScope(capabilitySnapshot, packageIDs: packageIDs) {
            required.insert("github")
        }
        for serviceType in connectorServiceTypes {
            if brokerOwnsConnectorConfiguration(serviceType),
               let tool = connectorToolName(serviceType) {
                required.insert(tool)
            }
        }
        for instructions in behaviorInstructions {
            required.formUnion(requiredToolNames(inBehaviorText: instructions))
        }
        return orderedToolNames(required)
    }

    static func connectorToolName(_ serviceType: String) -> String? {
        if let brokered = HostControlBrokeredServices.toolName(forServiceType: serviceType) {
            return brokered
        }
        switch serviceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "github", "gh":
            return "github"
        case "gcloud", "google_cloud", "googlecloud", "gcp":
            return "gcloud"
        default:
            return nil
        }
    }

    /// A connector is brokered because a typed handler in the broker reads its
    /// credentials, not because someone remembered to add it here. The list
    /// lives next to the handlers in `HostControlBrokeredServices` so the two
    /// cannot drift; a service that gains a handler is stripped from the
    /// agent's environment on the same commit.
    static func brokerOwnsConnectorConfiguration(_ serviceType: String) -> Bool {
        HostControlBrokeredServices.ownsConfiguration(ofServiceType: serviceType)
    }

    static func githubIsEnabled(
        for environment: WorkspaceExecutionEnvironment,
        capabilitySnapshot: CapabilitySnapshot
    ) -> Bool {
        isEnabled(for: environment)
            || !capabilitySnapshot.resolutionIsComplete
            || requiredToolNames(capabilitySnapshot: capabilitySnapshot).contains("github")
    }

    static func requiresNativeShellDenial(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        permissionPolicy: PermissionPolicy,
        contextText: String = "",
        capabilityScope: TaskCapabilityPromptScope? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil
    ) -> Bool {
        // Required, not offered. Withdrawing the provider's own shell is a real
        // cost to the run, and merely having a connector switched on is not a
        // reason to pay it - only a turn that actually routes host work is.
        let requiredTools = requiredToolNames(
            task: task,
            environment: environment,
            contextText: contextText,
            capabilityScope: capabilityScope,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements
        )
        return requiresNativeShellDenial(
            environment: environment,
            permissionPolicy: permissionPolicy,
            requiredTools: requiredTools
        )
    }

    /// Host-control capabilities and provider-native developer authority are
    /// independent policy layers. Ask keeps native shell behind ASTRA's typed
    /// capability/approval path, while Auto may use native developer tools on
    /// the host. A Docker workspace remains MCP-routed in every policy mode so
    /// host Bash cannot silently escape the selected execution environment.
    static func requiresNativeShellDenial(
        environment: WorkspaceExecutionEnvironment,
        permissionPolicy: PermissionPolicy,
        requiredTools: [String]
    ) -> Bool {
        if DockerWorkspaceMCPProjection.isEnabled(for: environment) {
            return true
        }
        return permissionPolicy != .autonomous && !requiredTools.isEmpty
    }

    /// Whether the policy render actually takes the provider's shell away. A
    /// CLI-relay runtime keeps it, because the relay is itself a shell command.
    /// `RemoteWorkspaceSSHRoute` reads this same answer, so the prompt cannot
    /// promise `ssh <alias>` in a shell the render withdrew.
    static func withdrawsNativeShell(
        environment: WorkspaceExecutionEnvironment,
        permissionPolicy: PermissionPolicy,
        requiredTools: [String],
        usesHostControlCLIRelay: Bool
    ) -> Bool {
        requiresNativeShellDenial(
            environment: environment,
            permissionPolicy: permissionPolicy,
            requiredTools: requiredTools
        ) && !usesHostControlCLIRelay
    }

    static func packageUsesHostControlRuntime(_ package: PluginPackage) -> Bool {
        if package.id == githubPackageID {
            return true
        }
        return package.skills.contains { skill in
            !requiredToolNames(inBehaviorText: skill.behaviorInstructions).isEmpty
        }
    }

    static func supportsHostControlPlane(runtime: AgentRuntimeID, executablePath: String = "") -> Bool {
        AgentRuntimeCapabilityProfileService
            .profile(for: runtime, executablePath: executablePath)
            .canDeliverHostControlPlaneMCP
    }

    static func runtimeSupportToolDescriptors(for runtime: AgentRuntimeID) -> [ProviderRuntimeSupportToolDescriptor] {
        runtimeSupportToolDescriptors(for: runtime, tools: toolNames)
    }

    static func runtimeSupportToolDescriptors(
        for runtime: AgentRuntimeID,
        tools requestedTools: [String]
    ) -> [ProviderRuntimeSupportToolDescriptor] {
        guard supportsHostControlPlane(runtime: runtime) else { return [] }
        return runtimeSupportToolDescriptors(tools: requestedTools)
    }

    static func runtimeSupportToolDescriptors(
        runtimeProfile: AgentRuntimeCapabilityProfile,
        tools requestedTools: [String]
    ) -> [ProviderRuntimeSupportToolDescriptor] {
        guard runtimeProfile.canDeliverHostControlPlaneMCP else { return [] }
        return runtimeSupportToolDescriptors(tools: requestedTools)
    }

    private static func runtimeSupportToolDescriptors(
        tools requestedTools: [String]
    ) -> [ProviderRuntimeSupportToolDescriptor] {
        let requested = requestedTools.filter { toolNames.contains($0) }
        return requested.map { tool in
            ProviderRuntimeSupportToolDescriptor(
                name: providerToolPermission(for: tool),
                purpose: runtimeSupportPurpose(for: tool),
                allowedInputKeys: allowedInputKeys(for: tool),
                deniedInputKeys: deniedInputKeys(for: tool),
                maxSummaryLength: 2_000
            )
        }
    }

    static func manifestServer() -> RunPermissionManifest.MCPServer {
        manifestServer(allowedTools: toolNames)
    }

    static func manifestServer(allowedTools requestedTools: [String]) -> RunPermissionManifest.MCPServer {
        let allowedTools = requestedTools.filter { toolNames.contains($0) }
        return RunPermissionManifest.MCPServer(
            id: serverID,
            packageID: "astra-builtin",
            displayName: "ASTRA Host Control Plane",
            transport: PluginMCPServer.Transport.stdio.rawValue,
            allowedTools: allowedTools,
            excludedTools: [],
            resourcesEnabled: false,
            promptsEnabled: false,
            trustLevel: PluginMCPServer.TrustLevel.high.rawValue
        )
    }

    static func resolvedServer(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        currentDirectory: String,
        runID: UUID?,
        taskEnvironment _: [String: String] = [:],
        contextText: String = "",
        capabilityScope: TaskCapabilityPromptScope? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil
    ) -> MCPRuntimeProjection.ResolvedServer? {
        let allowedTools = enabledToolNames(
            task: task,
            environment: environment,
            contextText: contextText,
            capabilityScope: capabilityScope,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements
        )
        guard !allowedTools.isEmpty else { return nil }
        let envKeys = environmentKeys()
        return MCPRuntimeProjection.ResolvedServer(
            packageID: "astra-builtin",
            server: PluginMCPServer(
                id: serverID,
                displayName: "ASTRA Host Control Plane",
                transport: .stdio,
                command: astraHostControlToolPath(),
                arguments: [],
                environmentKeys: envKeys,
                allowedTools: allowedTools,
                trustLevel: .high
            ),
            permittedEnvironmentKeys: Set(envKeys)
        )
    }

    static func environmentVariables(
        task: AgentTask,
        environment: WorkspaceExecutionEnvironment,
        currentDirectory: String,
        runID: UUID?,
        taskEnvironment _: [String: String] = [:],
        contextText: String = "",
        capabilityScope: TaskCapabilityPromptScope? = nil,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil,
        // The launch's resolved route, quoted by the broker when it refuses
        // a tool this run was not offered. Never derived here.
        sshRoute: RemoteWorkspaceSSHRoute? = nil
    ) -> [String: String] {
        let allowedTools = enabledToolNames(
            task: task,
            environment: environment,
            contextText: contextText,
            capabilityScope: capabilityScope,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements
        )
        guard !allowedTools.isEmpty else { return [:] }
        var output: [String: String] = [
            "ASTRA_HOST_CONTROL_GH_EXECUTABLE": detectExecutable("gh"),
            "ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE": detectExecutable("gcloud"),
            "ASTRA_HOST_CONTROL_BQ_EXECUTABLE": detectExecutable("bq"),
            "ASTRA_HOST_CONTROL_SSH_EXECUTABLE": detectExecutable("ssh", fallback: "/usr/bin/ssh"),
            "ASTRA_HOST_CONTROL_ALLOWED_TOOLS": allowedTools.joined(separator: ","),
            "ASTRA_HOST_CONTROL_CURRENT_DIRECTORY": currentDirectory,
            // Where a brokered tool puts anything it must not return inline.
            // The workspace root is the wrong place for that: it is usually a
            // git checkout, so a REDCap export dropped there is one `git add`
            // from being committed. The task folder is already the agreed home
            // for run artifacts.
            "ASTRA_HOST_CONTROL_TASK_FOLDER": TaskWorkspaceAccess(task: task).taskFolder,
            "ASTRA_HOST_CONTROL_TASK_ID": task.id.uuidString,
            "ASTRA_HOST_CONTROL_RUN_ID": runID?.uuidString ?? "run",
            "ASTRA_HOST_CONTROL_DIAGNOSTICS_HOST": diagnosticsHostPath(task: task),
            "ASTRA_HOST_CONTROL_ALLOWED_SSH_ALIASES": allowedSSHAliases(task: task).joined(separator: ",")
        ]
        if let brokerSocketPath = HostControlBrokerSessionRegistry.shared.endpoint(
            taskID: task.id,
            runID: runID
        ) {
            output[HostControlBrokerIPC.endpointEnvironmentKey] = brokerSocketPath
        }
        // Only prepared for a run whose provider sandboxes the socket away, so
        // projecting both is not a choice between transports. The helper tries
        // the socket first either way; this is the way through for the runs
        // that cannot open it.
        if let fileDrop = HostControlBrokerSessionRegistry.shared.fileDrop(
            taskID: task.id,
            runID: runID
        ) {
            output[HostControlBrokerFileDrop.directoryEnvironmentKey] = fileDrop.directory
            output[HostControlBrokerFileDrop.tokenEnvironmentKey] = fileDrop.token
        }
        output.merge(sshRoute?.hostControlEnvironment ?? [:]) { _, route in route }
        return output
    }

    static func providerToolPermission(for tool: String) -> String {
        "mcp__\(serverID)__\(tool)"
    }

    static func canonicalToolName(fromObservedToolName observedToolName: String, runtime: AgentRuntimeID) -> String? {
        let normalized = observedToolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        for tool in toolNames {
            let commonNames: Set<String> = [
                providerToolPermission(for: tool).lowercased(),
                "\(serverID).\(tool)".lowercased(),
                "\(serverID)/\(tool)".lowercased(),
                tool.lowercased()
            ]
            if commonNames.contains(normalized) {
                return tool
            }
            if runtime == .copilotCLI,
               normalized == copilotObservedToolName(for: tool).lowercased()
                    || normalized == copilotPermissionPattern(for: tool).lowercased() {
                return tool
            }
        }
        return nil
    }

    static func copilotObservedToolName(for tool: String) -> String {
        "\(serverID)-\(tool)"
    }

    static func copilotPermissionPattern(for tool: String) -> String {
        "\(serverID)(\(tool))"
    }

    private static let baseEnvironmentKeys = [
        "ASTRA_HOST_CONTROL_GH_EXECUTABLE",
        "ASTRA_HOST_CONTROL_GCLOUD_EXECUTABLE",
        "ASTRA_HOST_CONTROL_BQ_EXECUTABLE",
        "ASTRA_HOST_CONTROL_SSH_EXECUTABLE",
        "ASTRA_HOST_CONTROL_ALLOWED_SSH_ALIASES",
        HostControlSSHRoute.environmentKey,
        HostControlSSHRoute.targetsEnvironmentKey,
        "ASTRA_HOST_CONTROL_ALLOWED_TOOLS",
        "ASTRA_HOST_CONTROL_CURRENT_DIRECTORY",
        "ASTRA_HOST_CONTROL_TASK_FOLDER",
        "ASTRA_HOST_CONTROL_DIAGNOSTICS_HOST",
        "ASTRA_HOST_CONTROL_TASK_ID",
        "ASTRA_HOST_CONTROL_RUN_ID",
        HostControlBrokerIPC.endpointEnvironmentKey,
        HostControlBrokerFileDrop.directoryEnvironmentKey,
        HostControlBrokerFileDrop.tokenEnvironmentKey
    ]

    private static func environmentKeys() -> [String] {
        baseEnvironmentKeys.sorted()
    }

    private static func runtimeSupportPurpose(for tool: String) -> String {
        switch tool {
        case "mail":
            return "Read approved Outlook accounts, folders and messages through ASTRA; credentials stay in the app."
        case "history":
            return "Retrieve bounded pages of this task's original durable evidence without database or arbitrary file access."
        case "github":
            return "Run GitHub control-plane commands on the host through ASTRA without provider Bash, "
                + "or ask ASTRA to post a review file in the task directory, or to make a change the user asked for "
                + "(a comment, a review-thread reply or resolution, a pull request's title and description), "
                + "as the task's permission level allows."
        case "gcloud":
            return "Run read-only Google Cloud control-plane commands on the host through ASTRA without provider Bash."
        case "bq":
            return "Run BigQuery CLI help/version commands on the host through ASTRA without provider Bash."
        case "ssh":
            return "Use configured workspace SSH aliases on the host through ASTRA without accepting provider-supplied remote commands."
        case "jira":
            return "Use typed Jira connector operations through ASTRA's host control-plane bridge. "
                + "Reads return data; propose_issue, propose_comment, propose_update and propose_transition "
                + "stage a change in the task directory and never post to Jira themselves: ASTRA sends it "
                + "after the user approves it, or when proposed where the task's permission level does not ask."
        case "redcap":
            return "Use typed, read-only REDCap connector operations through ASTRA's host control-plane bridge. "
                + "Record and report exports are written to a file in the task directory, not returned inline."
        default:
            return "Use ASTRA's host control-plane bridge."
        }
    }

    private static func allowedInputKeys(for tool: String) -> [String] {
        switch tool {
        case "mail":
            return ["operation", "account", "query", "message_id", "limit"]
        case "history":
            return ["event_id", "before_id", "offset"]
        case "github":
            // `operation` and `review_file` are the typed request to post a
            // review file (`GitHubReviewHostControlOperations`), and the rest
            // name a change (`GitHubChangeHostControlOperations`); without
            // them such a call is stopped by the guard before the broker sees it.
            return ["arguments", "timeout_seconds", "operation", GitHubReviewHostControlOperations.reviewFileKey]
                + GitHubChangeHostControlOperations.inputKeys
        case "gcloud", "bq":
            return ["arguments", "timeout_seconds"]
        case "ssh":
            return ["alias", "timeout_seconds"]
        case "jira":
            // Every field a Jira proposal carries has to be listed, or the runtime
            // guard stops the run at the first proposal: an observed input key
            // outside this list is a policy violation, however well-formed the
            // broker would have found the call. `body` is deliberately absent from
            // the tool's vocabulary — it is on the guard's list of raw-HTTP keys —
            // which is why a comment's text is `comment`.
            return [
                "operation", "alias", "issue_key", "jql", "max_results", "start_at", "next_page_token",
                "project_key", "issue_type", "summary", "description", "priority", "labels",
                "assignee_account_id", "parent_key",
                "comment", "visibility", "transition_id", "transition_name", "resolution",
                "timeout_seconds"
            ]
        case "redcap":
            return ["operation", "alias", "fields", "forms", "records", "report_id", "raw_or_label", "timeout_seconds"]
        default:
            return []
        }
    }

    private static func deniedInputKeys(for tool: String) -> [String] {
        let allowed = Set(allowedInputKeys(for: tool) + ["cmd"])
        return ProviderRuntimeSupportToolDescriptor.defaultDeniedActionInputKeys.filter {
            !allowed.contains($0)
        }
    }

    private static func requiredToolNames(inBehaviorText text: String) -> [String] {
        var required = Set<String>()
        for chunk in hostControlRequirementChunks(text) {
            guard chunkDeclaresRequiredHostControl(chunk) else { continue }
            for tool in toolNames where chunkMentionsHostControlTool(chunk, tool: tool) {
                required.insert(tool)
            }
        }
        return orderedToolNames(required)
    }

    private static func hostControlRequirementChunks(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        return normalized
            .components(separatedBy: "\n\n")
            + normalized.components(separatedBy: .newlines)
    }

    private static func chunkDeclaresRequiredHostControl(_ chunk: String) -> Bool {
        let lower = chunk.lowercased()
        guard lower.contains("host-control") || lower.contains("host control") else { return false }
        if lower.contains("docker"),
           !lower.contains("non-docker"),
           !lower.contains("always"),
           !lower.contains("must") {
            return false
        }
        return lower.contains("always use")
            || lower.contains("must use")
            || lower.contains("required")
            || lower.contains("do not use bash")
            || lower.contains("do not use shell")
            || lower.contains("do not use direct")
            || lower.contains("do not use native")
            || lower.contains("bypass this broker")
            || lower.contains("never use")
            || (lower.contains("use astra") && lower.contains(" mcp tool"))
    }

    private static func chunkMentionsHostControlTool(_ chunk: String, tool: String) -> Bool {
        let lower = chunk.lowercased()
        return lower.contains(providerToolPermission(for: tool).lowercased())
            || lower.contains(copilotObservedToolName(for: tool).lowercased())
            || lower.contains("\(serverID).\(tool)".lowercased())
            || lower.contains("\(serverID)/\(tool)".lowercased())
    }

    private static func orderedToolNames(_ required: Set<String>) -> [String] {
        toolNames.filter { required.contains($0) }
    }

    private static func githubCapabilityIsInScope(
        _ snapshot: CapabilitySnapshot,
        packageIDs: Set<String>
    ) -> Bool {
        if packageIDs.contains(githubPackageID) {
            return true
        }
        return snapshot.behaviorSkills.contains { skill in
            if skill.originPackageID == githubPackageID {
                return true
            }
            return false
        }
    }

    private static func allowedSSHAliases(task: AgentTask) -> [String] {
        guard task.workspace != nil else { return [] }
        let values = LaunchSSHConnectionSnapshot.connections(for: task).flatMap { connection in
            [
                clean(connection.configAlias),
                clean(connection.name),
                clean(connection.sshTarget)
            ].compactMap { $0 }
        }
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private static func diagnosticsHostPath(task: AgentTask) -> String {
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskFolder.isEmpty else { return "" }
        return (taskFolder as NSString).appendingPathComponent("diagnostics")
    }

    private static func detectExecutable(_ name: String, fallback: String? = nil) -> String {
        RuntimePathResolver.detectExecutablePath(named: name, fallback: fallback ?? name)
    }

    private static func astraHostControlToolPath() -> String {
        (RuntimePathResolver.astraToolsPath as NSString).appendingPathComponent("astra-host-control")
    }

    private static func clean(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
