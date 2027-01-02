import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

struct CapabilityRuntimeIntegrityIssue: Equatable, Identifiable {
    enum Source: String {
        case enabledPackage = "enabled_package"
        case selectedPackageSkill = "selected_package_skill"
    }

    enum ResourceKind: String {
        case policy
        case skill
        case connector
        case localTool = "local_tool"
        case mcpServer = "mcp_server"
        case browserAdapter = "browser_adapter"
        case credential
        case executable
    }

    let packageID: String
    let packageName: String
    let source: Source
    let resourceKind: ResourceKind
    let resourceName: String
    let message: String

    var id: String {
        "\(source.rawValue):\(packageID):\(resourceKind.rawValue):\(resourceName)"
    }
}

enum CapabilityRuntimeIntegrityService {
    static func issues(
        for task: AgentTask,
        packages suppliedPackages: [PluginPackage]? = nil,
        checkExecutables: Bool = true,
        prerequisiteStatuses: [String: HealthStatus] = [:],
        policyContext: CapabilityCatalogPolicyContext? = nil,
        scope requestedScope: TaskCapabilityResolutionScope = .fullInventory,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        secretStore: SecretStore = KeychainSecretStore()
    ) -> [CapabilityRuntimeIntegrityIssue] {
        guard let workspace = task.workspace else { return [] }

        let packages = suppliedPackages ?? CapabilityRuntimeResourceMatcher.packageDefinitions(for: workspace)
        let rawEnabledPackageIDs = Set(workspace.enabledCapabilityIDs)
        let runtimePackPolicy = policyContext?.packPolicy ?? PackWorkspacePolicyProvider.resolvedPolicy(for: workspace)
        let runtimeEnabledPackageIDs = Set(
            CapabilityRuntimeResourceMatcher.enabledPackages(
                for: workspace,
                in: packages,
                approvalRecords: policyContext?.approvalRecords,
                packPolicy: runtimePackPolicy
            ).map(\.id)
        )
        let resolutionSnapshot = capabilityResolutionSnapshot ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: requestedScope.contextText
        )
        let resolvedScope = resolutionSnapshot.scope(requestedScope)
        let resolvedSkills = resolvedScope.behaviorSkills
        let resolvedConnectors = resolvedScope.connectors
        let resolvedTools = resolvedScope.localTools
        let enabledBrowserAdapters = Set(resolvedScope.enabledBrowserAdapters)
        // Resource EXISTENCE is judged against the full workspace inventory (before
        // focus-pruning), not the pruned launch scope. A workspace-enabled skill/
        // tool/connector that exists but was pruned for focus is still reachable —
        // the agent learns about it from the prompt's capability roster and can
        // invoke it under the permission gate — so it must not be reported as
        // "missing", which previously hard-failed the launch
        // (capability_runtime_resources_missing). Genuinely absent instances and
        // host problems (executable/auth/policy) below still surface only when
        // their package has a concrete runtime resource in the provider launch
        // scope.
        let reachableSkills = resolutionSnapshot.fullInventory.behaviorSkills
        let reachableConnectors = resolutionSnapshot.fullInventory.connectors
        let reachableTools = resolutionSnapshot.fullInventory.localTools
        let selectedSkillNames = liveSelectedPackageSkillNames(
            for: task,
            resolvedSkills: resolvedSkills,
            scope: requestedScope
        )
        let availableConnectors = availableConnectors(for: task)
        let switchedOff = task.workspace.map(ConnectionSwitch.offAccountIDs(in:)) ?? []
        let launchConnectorIDs = Set(resolvedConnectors.map(\.id))

        let contractIssues = PluginQueuedContractValidation.issues(in: workspace, packages: packages)
        let heldContracts = Set(contractIssues.map(\.packageID))
        var checks: [(PluginPackage, CapabilityRuntimeIntegrityIssue.Source)] = []
        for package in packages where rawEnabledPackageIDs.contains(package.id) && !heldContracts.contains(package.id) {
            if requestedScope.isProviderLaunch, let policyContext,
               case let decision = CapabilityCatalogPolicy.decision(for: package, context: policyContext), decision.awaitsApproval {
                // Decided here, not by the relevance matcher below: it drops
                // ordinary words, so it would miss "use Data App". The text is
                // the one the scope was resolved for: after "use New
                // Capability" stopped, "try again" still asks for it.
                if launchNeedsUnapprovedPackage(
                    package,
                    task: task,
                    contextText: resolutionSnapshot.providerLaunchContextText,
                    rowSkills: reachableSkills,
                    usableSkills: TaskCapabilityResolver(task: task).launchSkills,
                    resolvedScope: (resolvedSkills, resolvedScope.reachableLocalTools)
                ) {
                    checks.append((package, .enabledPackage))
                    continue
                }
                // With another reason to block it too, the checks below decide.
                if decision.awaitsApprovalOnly {
                    AppLogger.audit(.capabilityRuntimeIntegrity, category: "Capabilities", taskID: task.id, fields: [
                        "result": "withheld_pending_approval",
                        "package_id": package.id
                    ], level: .warning)
                    continue
                }
            }
            if runtimeEnabledPackageIDs.contains(package.id) {
                guard shouldCheckEnabledPackage(
                    package,
                    task: task,
                    scope: requestedScope,
                    resolvedSkills: resolvedSkills,
                    resolvedConnectors: resolvedConnectors,
                    resolvedTools: resolvedTools
                ) else {
                    continue
                }
            } else if let policyContext {
                let decision = CapabilityCatalogPolicy.decision(for: package, context: policyContext)
                guard shouldReportPolicyDeniedEnabledPackage(decision) else { continue }
            } else {
                continue
            }
            checks.append((package, .enabledPackage))
        }

        for package in packages where !rawEnabledPackageIDs.contains(package.id) && hasRuntimeCompanionResources(package) {
            let packageSkillNames = Set(package.skills.map { CapabilityRuntimeResourceMatcher.normalizedName($0.name) })
            guard !packageSkillNames.isDisjoint(with: selectedSkillNames) else { continue }
            checks.append((package, .selectedPackageSkill))
        }

        var seenChecks = Set<String>()
        var issues = contractIssues
        for (package, source) in checks where seenChecks.insert("\(source.rawValue):\(package.id)").inserted {
            if source == .enabledPackage,
               let policyContext {
                let decision = CapabilityCatalogPolicy.decision(for: package, context: policyContext)
                if !decision.canRun {
                    issues.append(issue(
                        package: package,
                        source: source,
                        kind: .policy,
                        name: package.name,
                        message: "catalog policy blocks runtime activation: \(decision.blockerMessages.joined(separator: "; "))"
                    ))
                    if shouldReportPolicyDeniedEnabledPackage(decision) {
                        continue
                    }
                }
            }
            issues += resourceIssues(
                package: package,
                source: source,
                reachableSkills: reachableSkills,
                reachableConnectors: reachableConnectors,
                launchConnectorIDs: launchConnectorIDs,
                availableConnectors: availableConnectors,
                switchedOffComponentIDs: switchedOffComponentIDs(of: package, for: task, off: switchedOff),
                reachableTools: reachableTools,
                enabledBrowserAdapters: enabledBrowserAdapters,
                prerequisiteStatuses: prerequisiteStatuses,
                checkExecutables: checkExecutables,
                secretStore: secretStore
            )
        }
        return issues
    }

    private static func shouldReportPolicyDeniedEnabledPackage(_ decision: CapabilityCatalogDecision) -> Bool {
        guard !decision.canRun else { return false }
        return decision.blockers.contains { blocker in
            switch blocker {
            case .packPolicyRestricted:
                return false
            default:
                return true
            }
        }
    }

    static func summaryFields(for issues: [CapabilityRuntimeIntegrityIssue]) -> [String: String] {
        [
            "missing_count": String(issues.count),
            "package_names": CapabilityAudit.compactNames(issues.map(\.packageName)),
            "resource_kinds": CapabilityAudit.compactNames(issues.map { $0.resourceKind.rawValue }),
            "resource_names": CapabilityAudit.compactNames(issues.map(\.resourceName)),
            "sources": CapabilityAudit.compactNames(issues.map { $0.source.rawValue })
        ]
    }

    static func userMessage(for issues: [CapabilityRuntimeIntegrityIssue]) -> String {
        let lines = issues.map { issue in
            "- \(issue.packageName): \(issue.message)"
        }
        return """
        ASTRA could not launch because one or more selected capabilities are not fully connected to runtime resources:

        \(lines.joined(separator: "\n"))

        Fix the capability in Manage Capabilities, or disable/exclude it for this task, then retry.
        """
    }

    private static func resourceIssues(
        package: PluginPackage,
        source: CapabilityRuntimeIntegrityIssue.Source,
        reachableSkills: [Skill],
        reachableConnectors: [Connector],
        launchConnectorIDs: Set<UUID>,
        availableConnectors: [Connector],
        switchedOffComponentIDs: Set<String>,
        reachableTools: [LocalTool],
        enabledBrowserAdapters: Set<String>,
        prerequisiteStatuses: [String: HealthStatus],
        checkExecutables: Bool,
        secretStore: SecretStore
    ) -> [CapabilityRuntimeIntegrityIssue] {
        var issues: [CapabilityRuntimeIntegrityIssue] = []

        if source == .enabledPackage {
            for pluginSkill in package.skills where !isPackageSkillResolved(
                pluginSkill,
                package: package,
                resolvedSkills: reachableSkills,
                resolvedConnectors: reachableConnectors,
                resolvedTools: reachableTools
            ) {
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .skill,
                    name: pluginSkill.name,
                    message: "skill \(pluginSkill.name) is not installed for this workspace"
                ))
            }
        }

        for pluginConnector in package.connectors {
            let matches = reachableConnectors.filter {
                CapabilityRuntimeResourceMatcher.connectorMatches(pluginConnector, connector: $0)
            }
            if matches.isEmpty {
                // The person switched every account of it off here: the run
                // goes without it, and that is no reason to stop the run.
                if switchedOffComponentIDs.contains(CapabilityResourceOrigin.componentID(for: pluginConnector)) { continue }
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .connector,
                    name: pluginConnector.name,
                    message: inactiveConnectorMessage(
                        for: pluginConnector,
                        availableConnectors: availableConnectors,
                        resolvedConnectors: reachableConnectors
                    )
                ))
                continue
            }

            let credentialGaps = connectorCredentialGaps(
                for: matches,
                secretStore: secretStore
            )
            let hasUsableCredentialSet = matches.contains {
                connectorHasUsableCredentials($0, secretStore: secretStore)
            }
            // A key the Keychain refused to read is not known to be missing.
            // After every ad-hoc rebuild macOS refuses the new binary until the
            // value is saved again (docs/code-signing.md); an interactive open
            // still pending refuses too. That blocks a launch that hands this
            // connector to the agent. A launch that leaves the connector out
            // never reads the key, so it must not fail over it.
            let onlyUnreadable = !credentialGaps.isEmpty && credentialGaps.allSatisfy(\.isUnreadableOnly)
            let connectorInLaunch = matches.contains { launchConnectorIDs.contains($0.id) }
            if !hasUsableCredentialSet, !onlyUnreadable || connectorInLaunch {
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .credential,
                    name: credentialIssueResourceName(
                        pluginConnector: pluginConnector,
                        gaps: credentialGaps
                    ),
                    message: credentialIssueMessage(
                        pluginConnector: pluginConnector,
                        gaps: credentialGaps
                    )
                ))
            }
        }

        for pluginTool in package.localTools {
            let matches = reachableTools.filter {
                CapabilityRuntimeResourceMatcher.toolMatches(pluginTool, tool: $0)
            }
            if matches.isEmpty {
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .localTool,
                    name: pluginTool.name,
                    message: "local tool \(pluginTool.name) is not active for this workspace"
                ))
                continue
            }

            if checkExecutables,
               pluginTool.toolType != "mcp",
               let missingCommand = missingExecutableCommand(for: pluginTool, matches: matches) {
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .executable,
                    name: missingCommand,
                    message: "local tool command \(missingCommand) is not installed or not executable"
                ))
            }
        }

        for server in package.mcpServers {
            if checkExecutables,
               server.transport == .stdio {
                let command = (server.command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if command.isEmpty || RuntimePathResolver.detectExecutablePath(named: command).isEmpty {
                    issues.append(issue(
                        package: package,
                        source: source,
                        kind: .mcpServer,
                        name: server.displayName,
                        message: "MCP server \(server.displayName) command \(command.isEmpty ? server.id : command) is not installed or not executable"
                    ))
                }
            }

            if server.transport != .stdio,
               server.url == nil {
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .mcpServer,
                    name: server.displayName,
                    message: "MCP server \(server.displayName) is missing a remote URL"
                ))
            }
        }

        for adapter in package.browserAdapters {
            guard let normalized = BrowserSiteAdapterID.normalized(adapter) else {
                issues.append(issue(
                    package: package,
                    source: source,
                    kind: .browserAdapter,
                    name: adapter,
                    message: "browser adapter \(adapter) is not known to ASTRA"
                ))
                continue
            }
            guard !enabledBrowserAdapters.contains(normalized) else { continue }
            issues.append(issue(
                package: package,
                source: source,
                kind: .browserAdapter,
                name: adapter,
                message: "browser adapter \(adapter) is not active for this workspace"
            ))
        }

        issues += CapabilityHealthService.prerequisiteIssues(
            for: package,
            statuses: prerequisiteStatuses
        ).map { healthIssue in
            issue(
                package: package,
                source: source,
                kind: resourceKind(for: healthIssue),
                name: healthIssue.resourceName,
                message: healthIssue.message
            )
        }

        return issues
    }

    private static func missingExecutableCommand(
        for pluginTool: PluginLocalTool,
        matches: [LocalTool]
    ) -> String? {
        let configuredCommands = matches
            .filter { $0.toolType != "mcp" }
            .map { $0.command.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let packageCommand = pluginTool.command.trimmingCharacters(in: .whitespacesAndNewlines)
        let commands = configuredCommands.isEmpty && !packageCommand.isEmpty
            ? [packageCommand]
            : configuredCommands
        guard !commands.isEmpty else { return nil }

        let missing = commands.filter {
            RuntimePathResolver.detectExecutablePath(named: $0).isEmpty
        }
        guard missing.count == commands.count else { return nil }
        return missing.joined(separator: ", ")
    }

    private struct ConnectorCredentialGap {
        let connector: Connector
        let missingKeys: [String]
        /// The Keychain refused to read them, so they are not known to be missing.
        let unreadableKeys: [String]
        let hasDeclaredKeys: Bool

        var isUnreadableOnly: Bool {
            hasDeclaredKeys && missingKeys.isEmpty && !unreadableKeys.isEmpty
        }
    }

    private struct ConnectorCredentialRequirements {
        let declaredKeys: [String]
        let missingKeys: [String]
        let unreadableKeys: [String]

        var isSatisfied: Bool { missingKeys.isEmpty && unreadableKeys.isEmpty }
    }

    private static func connectorHasUsableCredentials(
        _ connector: Connector,
        secretStore: SecretStore
    ) -> Bool {
        guard connector.authMethod != "none" else { return true }
        let requirements = connectorCredentialRequirements(for: connector, secretStore: secretStore)
        guard !requirements.declaredKeys.isEmpty else { return false }
        return requirements.isSatisfied
    }

    private static func connectorCredentialGaps(
        for connectors: [Connector],
        secretStore: SecretStore
    ) -> [ConnectorCredentialGap] {
        connectors.compactMap { connector in
            guard connector.authMethod != "none" else { return nil }
            let requirements = connectorCredentialRequirements(for: connector, secretStore: secretStore)
            guard !requirements.declaredKeys.isEmpty else {
                return ConnectorCredentialGap(
                    connector: connector,
                    missingKeys: [],
                    unreadableKeys: [],
                    hasDeclaredKeys: false
                )
            }
            guard !requirements.isSatisfied else { return nil }
            return ConnectorCredentialGap(
                connector: connector,
                missingKeys: requirements.missingKeys,
                unreadableKeys: requirements.unreadableKeys,
                hasDeclaredKeys: true
            )
        }
    }

    private static func connectorCredentialRequirements(
        for connector: Connector,
        secretStore: SecretStore
    ) -> ConnectorCredentialRequirements {
        let declaredKeys = normalizedCredentialKeys(for: connector)
        let entityIDs = KeychainSecretStore.connectorEntityIDs(for: connector)
        var missingKeys: [String] = []
        var unreadableKeys: [String] = []
        for key in declaredKeys {
            var refused = false
            let found = entityIDs.contains { entityID in
                switch secretStore.read(key: key, entityID: entityID) {
                case .value(let value):
                    return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                case .unavailable:
                    refused = true
                    return false
                case .missing:
                    return false
                }
            }
            guard !found else { continue }
            if refused { unreadableKeys.append(key) } else { missingKeys.append(key) }
        }
        return ConnectorCredentialRequirements(
            declaredKeys: declaredKeys,
            missingKeys: missingKeys,
            unreadableKeys: unreadableKeys
        )
    }

    private static func normalizedCredentialKeys(for connector: Connector) -> [String] {
        connector.credentialKeys
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func credentialIssueResourceName(
        pluginConnector: PluginConnector,
        gaps: [ConnectorCredentialGap]
    ) -> String {
        guard gaps.count == 1 else { return pluginConnector.name }
        return connectorDisplayName(gaps[0].connector, fallback: pluginConnector.name)
    }

    private static func credentialIssueMessage(
        pluginConnector: PluginConnector,
        gaps: [ConnectorCredentialGap]
    ) -> String {
        guard !gaps.isEmpty else {
            return "connector \(pluginConnector.name) is missing credentials"
        }
        if gaps.count == 1 {
            let gap = gaps[0]
            let name = connectorDisplayName(gap.connector, fallback: pluginConnector.name)
            guard gap.hasDeclaredKeys else {
                return "connector \(name) has no credentials configured"
            }
            return credentialGapMessage(
                subject: "connector \(name)",
                plural: false,
                missing: gap.missingKeys,
                unreadable: gap.unreadableKeys
            )
        }

        let names = CapabilityAudit.compactNames(
            gaps.map { connectorDisplayName($0.connector, fallback: pluginConnector.name) }
        )
        let missing = Set(gaps.flatMap(\.missingKeys)).sorted()
        // Not minus `missing`: a key absent on one connector and refused on
        // another still needs the recovery step for the refused one.
        let unreadable = Set(gaps.flatMap(\.unreadableKeys)).sorted()
        if missing.isEmpty && unreadable.isEmpty {
            return "matching connectors \(names) have no credentials configured"
        }
        return credentialGapMessage(
            subject: "matching connectors \(names)",
            plural: true,
            missing: missing,
            unreadable: unreadable
        )
    }

    private static func credentialGapMessage(
        subject: String,
        plural: Bool,
        missing: [String],
        unreadable: [String]
    ) -> String {
        var parts: [String] = []
        if !missing.isEmpty {
            let verb = plural ? "are missing Keychain values" : "is missing Keychain value"
            parts.append("\(verb): \(missing.joined(separator: ", "))")
        }
        if !unreadable.isEmpty {
            // `.unavailable` is any refused read, not proof of a saved value:
            // retry first, re-entry is for the refusal an update leaves behind.
            let one = unreadable.count == 1
            parts.append(
                "\(plural ? "have" : "has") \(one ? "a Keychain value" : "Keychain values") ASTRA could not read: "
                    + "\(unreadable.joined(separator: ", ")). Retry; if it keeps failing after ASTRA was "
                    + "rebuilt or updated, enter \(one ? "it" : "them") again in Connectors and save "
                    + "before testing"
            )
        }
        return "\(subject) \(parts.joined(separator: "; and "))"
    }

    private static func connectorDisplayName(
        _ connector: Connector,
        fallback: String
    ) -> String {
        let name = connector.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallback : name
    }

    private static func resourceKind(
        for issue: CapabilityHealthIssue
    ) -> CapabilityRuntimeIntegrityIssue.ResourceKind {
        switch issue.kind {
        case .missingBinary:
            return .executable
        case .unauthenticated:
            return .credential
        case .authorizationRequired:
            return .credential
        case .unresponsive, .notChecked:
            return .localTool
        }
    }

    private static func isPackageSkillResolved(
        _ pluginSkill: PluginSkill,
        package: PluginPackage,
        resolvedSkills: [Skill],
        resolvedConnectors: [Connector],
        resolvedTools: [LocalTool]
    ) -> Bool {
        if resolvedSkills.contains(where: {
            CapabilityRuntimeResourceMatcher.packageSkillMatches(
                pluginSkill,
                package: package,
                skill: $0
            )
        }) {
            return true
        }

        guard package.skills.count == 1 else { return false }
        let resolvedSkillIDs = Set(resolvedSkills.map(\.id))
        return companionSkills(
            for: package,
            resolvedConnectors: resolvedConnectors,
            resolvedTools: resolvedTools
        )
        .contains { resolvedSkillIDs.contains($0.id) }
    }

    private static func companionSkills(
        for package: PluginPackage,
        resolvedConnectors: [Connector],
        resolvedTools: [LocalTool]
    ) -> [Skill] {
        let connectorSkills = package.connectors.flatMap { pluginConnector in
            resolvedConnectors
                .filter { CapabilityRuntimeResourceMatcher.connectorMatches(pluginConnector, connector: $0) }
                .compactMap(\.skill)
        }
        let toolSkills = package.localTools.flatMap { pluginTool in
            resolvedTools
                .filter { CapabilityRuntimeResourceMatcher.toolMatches(pluginTool, tool: $0) }
                .compactMap(\.skill)
        }

        var seen = Set<UUID>()
        return (connectorSkills + toolSkills).filter { seen.insert($0.id).inserted }
    }

    private static func switchedOffComponentIDs(of package: PluginPackage, for task: AgentTask, off: Set<UUID>) -> Set<String> {
        guard !off.isEmpty, let workspace = task.workspace,
              let activation = WorkspaceCapabilityActivation.activation(for: package.id, in: workspace) else { return [] }
        return Set(package.connectors.map { CapabilityResourceOrigin.componentID(for: $0) }
            .filter { ConnectionSwitch.isWhollyOff(componentID: $0, on: activation, off: off) })
    }

    private static func availableConnectors(for task: AgentTask) -> [Connector] {
        var connectors = task.workspace?.connectors ?? []
        if let ctx = task.modelContext {
            let descriptor = FetchDescriptor<Connector>(predicate: #Predicate { $0.isGlobal == true })
            connectors += (try? ctx.fetch(descriptor)) ?? []
        }
        return uniqueConnectors(connectors)
    }

    private static func inactiveConnectorMessage(
        for pluginConnector: PluginConnector,
        availableConnectors: [Connector],
        resolvedConnectors: [Connector]
    ) -> String {
        let resolvedIDs = Set(resolvedConnectors.map(\.id))
        let inactiveMatches = availableConnectors.filter { connector in
            CapabilityRuntimeResourceMatcher.connectorMatches(pluginConnector, connector: connector)
                && !resolvedIDs.contains(connector.id)
        }

        guard let connector = inactiveMatches.first else {
            return "connector \(pluginConnector.name) is not configured or enabled for this workspace"
        }

        let displayName = connector.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? pluginConnector.name
            : connector.name
        if connector.isGlobal {
            return "shared connector \(displayName) is configured but disabled in this workspace; enable it in Connectors > Sharing or from the Shared Library list"
        }
        return "connector \(displayName) is configured but not active for this workspace"
    }

    /// The launch scope already leaves a package waiting for approval out, with
    /// its pinned skills, tools and snapshots (`TaskCapabilityResolver`), so the
    /// run can go on without it. It stops only when the turn asks for that
    /// package or one of its skills by name, or if a skill or tool of the
    /// package still reaches the run. An account it created does only when an
    /// approved plugin binds it.
    /// One shared word is not asking: "okay new one to review" stopped every
    /// launch in a workspace with "New Capability".
    private static func launchNeedsUnapprovedPackage(
        _ package: PluginPackage,
        task: AgentTask,
        contextText: String,
        rowSkills: [Skill],
        usableSkills: [Skill],
        resolvedScope: (skills: [Skill], tools: [LocalTool])
    ) -> Bool {
        if resolvedScope.skills.contains(where: { $0.originPackageID == package.id })
            || resolvedScope.tools.contains(where: { $0.originPackageID == package.id }) {
            return true
        }
        let turn = normalizedName(contextText)
        let text = turn.isEmpty ? normalizedName("\(task.title) \(task.goal)") : turn
        // Asking for one of its skills is asking for the package, unless a skill
        // the launch may use has that name. Its row may have been renamed.
        let usable = Set(usableSkills.map { normalizedName($0.name) })
        let rowNames = rowSkills.filter { CapabilityRuntimeResourceMatcher.isOrigin($0.originPackageID, in: [package.id]) }.map(\.name)
        let skills = (package.skills.map(\.name) + rowNames).filter { !usable.contains(normalizedName($0)) }
        let raw = turn.isEmpty ? "\(task.title)\n\(task.goal)" : contextText
        if skills.contains(where: { isWrittenAsAName($0, in: raw) }) { return true }
        // A one-word tag ("review") is ordinary wording; "google-drive" is a name.
        let names = [normalizedName(package.name)]
            + (package.tags + skills).map(normalizedName).filter { $0.contains(" ") }
        return names.contains { name in
            guard !name.isEmpty else { return false }
            return isWrittenWithoutSpaces(name) ? text.contains(name) : " \(text) ".contains(" \(name) ")
        }
    }

    /// A one-word skill name may be ordinary wording ("please review this"), so
    /// it counts only with its own capital and not where a sentence starts:
    /// "use Checklist".
    private static func isWrittenAsAName(_ name: String, in text: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.first?.isUppercase == true else { return false }
        var start = text.startIndex
        while let found = text.range(of: name, range: start..<text.endIndex) {
            start = found.upperBound
            let before = text[..<found.lowerBound]
            if let next = text[found.upperBound...].first, next.isLetter || next.isNumber { continue }
            guard before.last?.isLetter != true, before.last?.isNumber != true,
                  let previous = before.last(where: { $0.isNewline || !$0.isWhitespace }),
                  !previous.isNewline, !".!?:;".contains(previous) else { continue }
            return true
        }
        return false
    }

    /// Words in any script, apart by one space. `normalizedSearchText` keeps
    /// only ASCII, so a name such as "レビュー" came out empty and never matched.
    private static func normalizedName(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    /// Chinese, Japanese and Thai put no space around a name, and Korean adds
    /// its particles to it.
    private static func isWrittenWithoutSpaces(_ name: String) -> Bool {
        name.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Thai}]"#, options: .regularExpression) != nil
    }

    private static func shouldCheckEnabledPackage(
        _ package: PluginPackage,
        task: AgentTask,
        scope: TaskCapabilityResolutionScope,
        resolvedSkills: [Skill],
        resolvedConnectors: [Connector],
        resolvedTools: [LocalTool]
    ) -> Bool {
        guard scope.isProviderLaunch else { return true }

        if packageHasScopedRuntimeResource(
            package,
            resolvedSkills: resolvedSkills,
            resolvedConnectors: resolvedConnectors,
            resolvedTools: resolvedTools
        ) {
            return true
        }

        return packageMatchesTaskIntent(package, task: task, contextText: scope.contextText)
    }

    private static func packageHasScopedRuntimeResource(
        _ package: PluginPackage,
        resolvedSkills: [Skill],
        resolvedConnectors: [Connector],
        resolvedTools: [LocalTool]
    ) -> Bool {
        if package.skills.contains(where: { pluginSkill in
            resolvedSkills.contains { CapabilityRuntimeResourceMatcher.skillMatches(pluginSkill, skill: $0) }
        }) {
            return true
        }

        if package.connectors.contains(where: { pluginConnector in
            resolvedConnectors.contains { CapabilityRuntimeResourceMatcher.connectorMatches(pluginConnector, connector: $0) }
        }) {
            return true
        }

        return package.localTools.contains { pluginTool in
            resolvedTools.contains { CapabilityRuntimeResourceMatcher.toolMatches(pluginTool, tool: $0) }
        }
    }

    private static func packageMatchesTaskIntent(
        _ package: PluginPackage,
        task: AgentTask,
        contextText: String
    ) -> Bool {
        let taskText = TaskContextStateManager.capabilitySearchText(
            for: task,
            contextText: contextText
        )
        let taskTokens = searchTokens(taskText)
        guard !taskTokens.isEmpty else { return false }

        // Only text that says what the package is about counts. A skill's
        // `behaviorInstructions` is long prose written for the agent ("then",
        // "line", "second", "not"), so reading it made any ordinary turn look
        // like it was about the package, and a package that is enabled but not
        // connected then failed a launch that never asked for it. The launch
        // scope picks skills by name and description too
        // (`TaskCapabilityResolver.matchesSkill`).
        let packageText = [
            package.id,
            package.name,
            package.description,
            package.category,
            package.tags.joined(separator: " "),
            package.skills.map { "\($0.name) \($0.description)" }.joined(separator: " "),
            package.connectors.map { "\($0.name) \($0.serviceType) \($0.description) \($0.baseURL)" }.joined(separator: " "),
            package.localTools.map { "\($0.name) \($0.command) \($0.description)" }.joined(separator: " "),
            package.mcpServers.map { "\($0.id) \($0.displayName) \($0.command ?? "") \($0.url?.absoluteString ?? "")" }.joined(separator: " "),
            package.browserAdapters.joined(separator: " ")
        ].joined(separator: " ")
        let packageTokens = searchTokens(packageText)
        guard !packageTokens.isEmpty else { return false }

        return !taskTokens.isDisjoint(with: packageTokens)
    }

    private static func searchTokens(_ text: String) -> Set<String> {
        var tokens = Set<String>()
        let normalized = normalizedSearchText(text)
        // A product name made only of generic words still names the product.
        let padded = " \(normalized) "
        for phrase in intentPhrases where padded.contains(" \(phrase) ") {
            tokens.insert(phrase)
        }
        for token in normalized.split(separator: " ").map(String.init) {
            guard token.count >= 3, !genericIntentTokens.contains(token) else { continue }
            tokens.insert(token)
            if token.count > 4, token.hasSuffix("s") {
                tokens.insert(String(token.dropLast()))
            }
        }
        return tokens
    }

    private static func normalizedSearchText(_ text: String) -> String {
        text
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func liveSelectedPackageSkillNames(
        for task: AgentTask,
        resolvedSkills: [Skill],
        scope: TaskCapabilityResolutionScope
    ) -> Set<String> {
        // Snapshots are durable history for prompt reconstruction. They can outlive
        // the user's current capability selection, so only live task skills should
        // trigger selected-package launch blockers.
        let skills = scope.isProviderLaunch ? resolvedSkills : task.skills
        return Set(
            skills.map(\.name)
                .map(CapabilityRuntimeResourceMatcher.normalizedName)
                .filter { !$0.isEmpty }
        )
    }

    private static func hasRuntimeCompanionResources(_ package: PluginPackage) -> Bool {
        !package.connectors.isEmpty
            || !package.localTools.isEmpty
            || !package.mcpServers.isEmpty
            || !package.browserAdapters.isEmpty
            || HostControlPlaneMCPProjection.packageUsesHostControlRuntime(package)
    }

    /// Names whose words are all in `genericIntentTokens`, so the single-word
    /// match cannot see them: "run cat on the file" is not a request for Cloud
    /// Run, but "list Cloud Run services" is (tag `cloud-run`). Written the way
    /// `normalizedSearchText` leaves them.
    private static let intentPhrases: [String] = [
        "cloud run"
    ]

    private static let genericIntentTokens: Set<String> = [
        "agent",
        "and",
        "api",
        "app",
        "after",
        "are",
        "before",
        "can",
        "browser",
        "capability",
        "check",
        "cloud",
        "code",
        "connector",
        "content",
        "create",
        "current",
        "data",
        "delete",
        "deliver",
        "develop",
        "demo",
        "doc",
        "document",
        "docker",
        "download",
        "file",
        "files",
        "for",
        "forward",
        "from",
        "generate",
        "get",
        "html",
        "implement",
        "inspect",
        "javascript",
        "list",
        "local",
        "look",
        "manage",
        "make",
        "must",
        "only",
        "open",
        "page",
        "plugin",
        "produce",
        "prototype",
        "project",
        "query",
        "read",
        "render",
        "reply",
        "resource",
        "resources",
        // "run cat on the file" is not a request for Cloud Run (tag `cloud-run`);
        // the product name is matched whole through `intentPhrases`.
        "run",
        "scaffold",
        "search",
        "service",
        "shared",
        "show",
        "site",
        "summarize",
        "summary",
        "task",
        "the",
        "this",
        "through",
        "tool",
        "tools",
        "use",
        "user",
        "via",
        "web",
        "webpage",
        "website",
        "when",
        "with",
        "work",
        "workflow",
        "workspace",
        "write",
        // "Can you ..." is not a request for Jira ("... for you to approve").
        "you"
    ]

    private static func issue(
        package: PluginPackage,
        source: CapabilityRuntimeIntegrityIssue.Source,
        kind: CapabilityRuntimeIntegrityIssue.ResourceKind,
        name: String,
        message: String
    ) -> CapabilityRuntimeIntegrityIssue {
        CapabilityRuntimeIntegrityIssue(
            packageID: package.id,
            packageName: package.name,
            source: source,
            resourceKind: kind,
            resourceName: name,
            message: message
        )
    }

    private static func uniqueConnectors(_ connectors: [Connector]) -> [Connector] {
        var seen = Set<UUID>()
        return connectors.filter { seen.insert($0.id).inserted }
    }
}
