import Foundation
import ASTRACore
import ASTRAModels

enum AgentPromptConnectorContextBuilder {
    static func section(
        from capabilityScope: TaskCapabilityPromptScope,
        task: AgentTask,
        runtime: AgentRuntimeID? = nil,
        credentialExposurePolicy: ConnectorRuntimeProjection.CredentialExposurePolicy? = nil,
        runtimeCapabilityProfile: AgentRuntimeCapabilityProfile? = nil
    ) -> PromptContextSection? {
        let exposurePolicy = credentialExposurePolicy ?? .approvedLabels(
            Set(TaskRuntimePermissionGrants.approvedCredentialLabels(for: task))
        )
        // Aliases resolve over the reachable set so they match the ones the
        // launch environment and the broker routes use; only the descriptions
        // below are limited to what this turn narrates.
        let projection = ConnectorRuntimeProjection(
            connectors: capabilityScope.reachableConnectors,
            credentialExposurePolicy: exposurePolicy
        )
        let aliasesByID = projection.aliasesByConnectorID
        let bindingsByConnectorID = Dictionary(grouping: projection.environmentBindings(), by: \.connectorID)
        let dockerRouted = DockerWorkspaceMCPProjection.isEnabled(for: DockerExecutionPlanner.resolveEnvironment(for: task))
        // The launch-resolved profile when the caller has one, and a resolved
        // profile either way. The static table says Copilot cannot carry the
        // host control plane; a Copilot build with `--additional-mcp-config`
        // can, and the launch attaches the route. Describing that run from the
        // table prints "Route UNAVAILABLE" over a live route, which the agent
        // reports back to the user as a broken connector.
        let runtimeProfile = runtimeCapabilityProfile
            ?? AgentRuntimeCapabilityProfileService.detectedProfile(for: runtime ?? task.resolvedRuntimeID)
        let usesHostControlCLIRelay = runtimeProfile.usesHostControlCLIRelay
        // The prompt must name the route the run actually gets, which is the
        // *offered* set — what gets attached — not the *required* set, which
        // only says what would abort the launch if it were missing. Naming a
        // route this runtime cannot carry is worse than naming none: the
        // agent tries it, fails, and reports the connector as broken.
        let hostControlTools: Set<String> = runtimeProfile.canDeliverHostControlPlane || dockerRouted
            ? Set(
                dockerRouted
                    ? HostControlPlaneMCPProjection.toolNames
                    : HostControlPlaneMCPProjection.offeredToolNames(capabilityScope: capabilityScope)
            )
            : []

        var routedMutableService = false
        let connectorDescriptions = capabilityScope.connectors.map { conn in
            let serviceType = conn.serviceType
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let hostControlTool = HostControlPlaneMCPProjection.connectorToolName(serviceType)
            let hostControlRouted = hostControlTool.map(hostControlTools.contains) == true
            if hostControlRouted, ConnectorMutationOperations.supportsMutation(serviceType: serviceType) {
                routedMutableService = true
            }
            return connectorDescription(
                connector: conn,
                alias: aliasesByID[conn.id] ?? ConnectorRuntimeProjection.alias(for: conn),
                bindings: bindingsByConnectorID[conn.id] ?? [],
                hostControlRouted: hostControlRouted,
                // Not gated on `hostControlRouted`: the launch environment strips a
                // brokered connector's credentials whether or not the broker tool
                // reached this runtime, so printing the env vars when it did not
                // would advertise variables the process does not have.
                brokerOwnsConnectorConfiguration: HostControlPlaneMCPProjection
                    .brokerOwnsConnectorConfiguration(serviceType),
                usesHostControlCLIRelay: usesHostControlCLIRelay
            )
        }
        // Turn-relevance decides what gets described in full, never what the run
        // can reach. Anything reachable but not described still gets named with
        // its route, because the failure this prevents is the agent reading a
        // silent prompt and telling the user it has no access to a connector
        // they enabled and can see marked Ready.
        let alsoReachable = capabilityScope.reachableButNotNarratedConnectors.map { conn in
            let serviceType = conn.serviceType
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let alias = aliasesByID[conn.id] ?? ConnectorRuntimeProjection.alias(for: conn)
            let route: String
            if let tool = HostControlPlaneMCPProjection.connectorToolName(serviceType),
               hostControlTools.contains(tool) {
                if tool == "mail" {
                    route = mailRuntimeExample(accountID: conn.id, usesHostControlCLIRelay: usesHostControlCLIRelay)
                } else {
                    route = usesHostControlCLIRelay
                        ? #"astra-host-control \#(tool) --operation status --alias "\#(alias)""#
                        : #"mcp__astra_host__\#(tool) with {"operation":"status","alias":"\#(alias)"}"#
                }
            } else if HostControlPlaneMCPProjection.brokerOwnsConnectorConfiguration(serviceType) {
                // A brokered connector's credentials never enter the process
                // environment, so pointing at env vars here would name
                // variables the run does not have. Say what is true instead:
                // enabled, but no transport on this runtime can carry it.
                route = "enabled, but no host-tool route on this runtime"
                    + " - tell the user it needs a runtime with ASTRA host tools"
            } else {
                route = "connector env vars, alias \(alias)"
            }
            return "[\(conn.name)] \(conn.serviceType) - \(route)"
        }

        guard !connectorDescriptions.isEmpty || !alsoReachable.isEmpty else { return nil }

        var body = ""
        if !connectorDescriptions.isEmpty {
            body += """
            Available Connectors (ASTRA lists only provider-visible env vars; brokered connector credentials remain inside ASTRA):
            \(connectorDescriptions.joined(separator: "\n\n"))


            """
        }
        if !alsoReachable.isEmpty {
            body += """
            Also connected and callable in this run (details omitted because this turn did not appear to need them - if the user asks for one of these, use it, do not report it as unavailable):
            \(alsoReachable.joined(separator: "\n"))


            """
        }

        return PromptContextSection(
            kind: .tools,
            text: body + """
            The connector details and runtime routes above are authoritative for this run. Use env vars only when they are explicitly listed. When more than one connector of the same service is available, use its name or alias. If the user request is ambiguous, ask which connector to use before calling external APIs.

            \(connectorAPIGuidance(
                dockerRouted: dockerRouted,
                usesWorkspaceCLIRelay: runtimeProfile.usesDockerWorkspaceCLIRelay,
                usesHostControlCLIRelay: usesHostControlCLIRelay
            ))\(routedMutableService ? "\n\n" + HostControlPlanePromptGuidance.mutationUnderReviewContract(usesHostControlCLIRelay: usesHostControlCLIRelay) : "")
            """,
            sourcePointers: connectorSourcePointers(capabilityScope.reachableConnectors)
        )
    }

    private static func connectorDescription(
        connector: Connector,
        alias: String,
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        hostControlRouted: Bool,
        brokerOwnsConnectorConfiguration: Bool,
        usesHostControlCLIRelay: Bool
    ) -> String {
        let providerBindings = brokerOwnsConnectorConfiguration ? [] : bindings
        let credentialBindings = providerBindings.filter {
            $0.kind == .credential && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let configBindings = providerBindings.filter { $0.kind == .config }
        let configuredCredentialKeys = Set(credentialBindings.map(\.originalKey))
        let missingCredentialKeys = connector.credentialKeys.filter { !configuredCredentialKeys.contains($0) }

        var desc = "[\(connector.name)] \(connector.serviceType) - \(connector.connectorDescription)"
        desc += "\n  Alias: \(alias)"
        if !connector.baseURL.isEmpty { desc += "\n  Base URL: \(connector.baseURL)" }
        if !configBindings.isEmpty {
            let configs = configBindings
                .sorted { $0.envKey < $1.envKey }
                .map { "\($0.originalKey): \($0.value)" }
                .joined(separator: ", ")
            desc += "\n  Config: \(configs)"
        }
        if !providerBindings.isEmpty {
            let rendered = providerBindings
                .sorted { $0.envKey < $1.envKey }
                .map { "\($0.logicalName): $\($0.envKey)" }
                .joined(separator: ", ")
            desc += "\n  Connector env vars: \(rendered)"
        }
        if !credentialBindings.isEmpty {
            let rendered = credentialBindings
                .sorted { $0.envKey < $1.envKey }
                .map(\.envKey)
                .joined(separator: ", ")
            desc += "\n  Credentials ALREADY SET in your environment: \(rendered) - use os.environ[\"KEY\"] directly, do NOT ask the user for these"
        }
        if !brokerOwnsConnectorConfiguration, !missingCredentialKeys.isEmpty {
            desc += "\n  Credentials NOT configured (ask user to fill them in workspace settings): \(missingCredentialKeys.joined(separator: ", "))"
        }
        if brokerOwnsConnectorConfiguration, !hostControlRouted {
            // The distinction the agent otherwise gets wrong: this is a missing
            // route, not a missing credential. ASTRA holds the credential and
            // will not hand it over, so asking the user for it cannot help.
            desc += "\n  Route UNAVAILABLE in this run: this connector is reachable only through the ASTRA host-control broker. Report that the route is unavailable - do not ask for credentials and do not call the API directly."
        }
        if !configBindings.isEmpty {
            let rendered = configBindings
                .sorted { $0.envKey < $1.envKey }
                .map(\.envKey)
                .joined(separator: ", ")
            desc += "\n  Config env vars: \(rendered)"
        }
        if let example = connectorRuntimeExample(
            for: connector,
            alias: alias,
            bindings: providerBindings,
            hostControlRouted: hostControlRouted,
            usesHostControlCLIRelay: usesHostControlCLIRelay
        ) {
            desc += "\n  Runtime example: \(example)"
        }
        desc += "\n  Auth: \(connector.authMethod)"
        if !connector.notes.isEmpty { desc += "\n  Notes: \(connector.notes)" }
        return desc
    }

    private static func connectorAPIGuidance(
        dockerRouted: Bool,
        usesWorkspaceCLIRelay: Bool,
        usesHostControlCLIRelay: Bool
    ) -> String {
        if dockerRouted, usesWorkspaceCLIRelay {
            return DockerWorkspaceRelayPromptGuidance.connectorAPIGuidance
        }
        if dockerRouted {
            return HostControlPlanePromptGuidance.dockerConnectorAPIGuidance
        }
        if usesHostControlCLIRelay {
            return """
            IMPORTANT: When a connector has an `astra-host-control` runtime example, invoke exactly that typed broker command through the shell. Do not use curl, raw REST, or connector credential env vars. The command is process-bound to this run and returns only broker-approved operation results.
            """
        }
        return """
        IMPORTANT: When a connector has an ASTRA host-control runtime example, use that typed broker route and do not use Bash for the connector. For other authenticated APIs, use Bash with curl/python and the listed env var tokens - NOT WebFetch. \
        WebFetch cannot handle SSO, session cookies, or token-based auth headers. Follow the per-connector runtime examples above and use only credential env vars explicitly listed in this section.
        """
    }

    private static func connectorRuntimeExample(
        for connector: Connector,
        alias: String,
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        hostControlRouted: Bool,
        usesHostControlCLIRelay: Bool
    ) -> String? {
        let serviceType = connector.serviceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch serviceType {
        case "stanford_outlook_mail":
            return hostControlRouted ? mailRuntimeExample(accountID: connector.id,
                usesHostControlCLIRelay: usesHostControlCLIRelay) : nil
        case "jira":
            return jiraRuntimeExample(
                for: connector,
                alias: alias,
                bindings: bindings,
                hostControlRouted: hostControlRouted,
                usesHostControlCLIRelay: usesHostControlCLIRelay
            )
        case "redcap":
            return redcapRuntimeExample(
                alias: alias,
                bindings: bindings,
                hostControlRouted: hostControlRouted,
                usesHostControlCLIRelay: usesHostControlCLIRelay
            )
        case "gcloud", "google_cloud", "googlecloud", "gcp":
            return gcloudRuntimeExample(
                bindings: bindings,
                hostControlRouted: hostControlRouted,
                usesHostControlCLIRelay: usesHostControlCLIRelay
            )
        default:
            return nil
        }
    }

    private static func mailRuntimeExample(accountID: UUID, usesHostControlCLIRelay: Bool) -> String {
        if usesHostControlCLIRelay {
            return "astra-host-control mail folders --account " + accountID.uuidString
        }
        return #"mcp__astra_host__mail with {"operation":"folders","account":"\#(accountID.uuidString)"}"#
    }

    private static func jiraRuntimeExample(
        for connector: Connector,
        alias: String,
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        hostControlRouted: Bool,
        usesHostControlCLIRelay: Bool
    ) -> String? {
        if hostControlRouted {
            if usesHostControlCLIRelay {
                // Each line must be independently runnable: the relay tokenizer rejects
                // `;` and every other shell metacharacter, so joining the two commands
                // into one line would make the copied example unrunnable.
                return #"astra-host-control jira --operation status --alias "\#(alias)""#
                    + "\n  Runtime example (reads): "
                    + #"astra-host-control jira --operation search-jql --alias "\#(alias)" --jql "project = KEY" --max-results 1"#
                    // Writes are staged, never sent, and the fields travel in a
                    // file: this line names the file, not the ticket text.
                    + "\n  Runtime example (stage a write for the user to approve; the fields are a JSON object in a .json file in the task output folder): "
                    + #"astra-host-control jira --operation propose-comment --alias "\#(alias)" --arguments-file jira_comment.json"#
            }
            return #"mcp__astra_host__jira with {"operation":"status","alias":"\#(alias)"}; for reads use {"operation":"search_jql","alias":"\#(alias)","jql":"project = KEY","max_results":1}; to stage a comment for the user to approve use {"operation":"propose_comment","alias":"\#(alias)","issue_key":"KEY-1","comment":"text","visibility":"public"}"#
        }
        guard let baseURL = runtimeURLBase(
            bindings: bindings,
            logicalNames: ["baseURL", "jiraBaseURL", "url"],
            originalKeys: ["JIRA_BASE_URL", "BASE_URL", "URL"],
            keyFragments: ["BASE_URL"]
        ) else {
            return nil
        }
        guard let email = runtimeEnvValue(
            bindings: bindings,
            logicalNames: ["email", "jiraEmail", "username"],
            originalKeys: ["JIRA_EMAIL", "EMAIL", "USERNAME"],
            keyFragments: ["EMAIL", "USERNAME"],
            preferredKind: .credential
        ),
              let token = runtimeEnvValue(
            bindings: bindings,
            logicalNames: ["apiToken", "token", "jiraAPIToken"],
            originalKeys: ["JIRA_API_TOKEN", "API_TOKEN", "TOKEN"],
            keyFragments: ["API_TOKEN", "TOKEN"],
            preferredKind: .credential
        ) else {
            return nil
        }
        let url = shellQuote("\(baseURL)/rest/api/3/mypermissions?permissions=BROWSE_PROJECTS")
        return #"curl -s -u "\#(email):\#(token)" -H "Content-Type: application/json" "\#(url)""#
    }

    private static func redcapRuntimeExample(
        alias: String,
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        hostControlRouted: Bool,
        usesHostControlCLIRelay: Bool
    ) -> String? {
        if hostControlRouted {
            if usesHostControlCLIRelay {
                // One runnable command per line: the relay tokenizer rejects `;`.
                return #"astra-host-control redcap --operation status --alias "\#(alias)""#
                    + "\n  Runtime example (reads): "
                    + #"astra-host-control redcap --operation metadata --alias "\#(alias)""#
            }
            return #"mcp__astra_host__redcap with {"operation":"status","alias":"\#(alias)"}; for study structure use {"operation":"metadata","alias":"\#(alias)"}, and for subject data {"operation":"record","alias":"\#(alias)"}, which writes rows to a file in the task folder and returns the path"#
        }
        guard let url = runtimeURLBase(
            bindings: bindings,
            logicalNames: ["apiURL", "baseURL", "url"],
            originalKeys: ["REDCAP_API_URL", "API_URL", "BASE_URL", "URL"],
            keyFragments: ["API_URL", "BASE_URL"]
        ) else {
            return nil
        }
        guard let token = runtimeEnvValue(
            bindings: bindings,
            logicalNames: ["apiToken", "token", "redcapAPIToken"],
            originalKeys: ["REDCAP_API_TOKEN", "API_TOKEN", "TOKEN"],
            keyFragments: ["API_TOKEN", "TOKEN"],
            preferredKind: .credential
        ) else {
            return nil
        }
        let quotedURL = shellQuote(url)
        return #"curl -sS -H "Content-Type: application/x-www-form-urlencoded" -H "Accept: application/json" -X POST --data-urlencode "token=\#(token)" --data-urlencode "content=project" --data-urlencode "format=json" --data-urlencode "returnFormat=json" "\#(quotedURL)""#
    }

    private static func gcloudRuntimeExample(
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        hostControlRouted: Bool,
        usesHostControlCLIRelay: Bool
    ) -> String? {
        // Broker routes execute a literal argv - no shell, no `$VAR` expansion - and the
        // CLI relay tokenizer rejects `$` outright, so a routed example must carry the
        // resolved config value. These are the same values this section already prints
        // on the `Config:` line, so nothing extra is disclosed.
        let project = gcloudArgumentValue(
            matchingBinding(
                in: bindings,
                logicalNames: ["project", "gcpProject", "projectID"],
                originalKeys: ["GCP_PROJECT", "PROJECT", "PROJECT_ID"],
                keyFragments: ["PROJECT"],
                preferredKind: .config
            ),
            hostControlRouted: hostControlRouted
        )
        let region = gcloudArgumentValue(
            matchingBinding(
                in: bindings,
                logicalNames: ["region", "gcpRegion"],
                originalKeys: ["GCP_REGION", "REGION"],
                keyFragments: ["REGION"],
                preferredKind: .config
            ),
            hostControlRouted: hostControlRouted
        )

        let arguments: String
        if let project, let region {
            arguments = #"run services list --project "\#(project)" --region "\#(region)" --format=json"#
        } else if let project {
            arguments = #"projects describe "\#(project)" --format=json"#
        } else if let region {
            arguments = #"run services list --region "\#(region)" --format=json"#
        } else {
            return nil
        }
        if hostControlRouted {
            if usesHostControlCLIRelay {
                return "astra-host-control gcloud -- \(arguments)"
            }
            return "mcp__astra_host__gcloud with an arguments array equivalent to: \(arguments)"
        }
        return "gcloud \(arguments)"
    }

    /// Env-var token for direct shell use, resolved literal for broker-routed examples.
    private static func gcloudArgumentValue(
        _ binding: ConnectorRuntimeProjection.EnvironmentBinding?,
        hostControlRouted: Bool
    ) -> String? {
        guard let binding else { return nil }
        guard hostControlRouted else { return "$\(binding.envKey)" }
        let literal = binding.value.trimmingCharacters(in: .whitespacesAndNewlines)
        // A value carrying shell metacharacters would be rejected by the relay tokenizer,
        // so drop it rather than emit an example the agent cannot run.
        guard !literal.isEmpty,
              literal.rangeOfCharacter(from: hostControlRelayUnsafeCharacters) == nil else {
            return nil
        }
        return literal
    }

    private static let hostControlRelayUnsafeCharacters = CharacterSet(
        charactersIn: ";&|<>\n\r`$(){}~*?[]#!\"'\\"
    )

    private static func runtimeEnvValue(
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        logicalNames: Set<String>,
        originalKeys: Set<String>,
        keyFragments: [String],
        preferredKind: ConnectorRuntimeProjection.BindingKind
    ) -> String? {
        guard let binding = matchingBinding(
            in: bindings,
            logicalNames: logicalNames,
            originalKeys: originalKeys,
            keyFragments: keyFragments,
            preferredKind: preferredKind
        ) else {
            return nil
        }
        return "$\(binding.envKey)"
    }

    private static func runtimeURLBase(
        bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        logicalNames: Set<String>,
        originalKeys: Set<String>,
        keyFragments: [String]
    ) -> String? {
        if let binding = matchingBinding(
            in: bindings,
            logicalNames: logicalNames,
            originalKeys: originalKeys,
            keyFragments: keyFragments,
            preferredKind: .config
        ) {
            return "${\(binding.envKey)}"
        }
        return nil
    }

    private static func matchingBinding(
        in bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        logicalNames: Set<String>,
        originalKeys: Set<String>,
        keyFragments: [String],
        preferredKind: ConnectorRuntimeProjection.BindingKind
    ) -> ConnectorRuntimeProjection.EnvironmentBinding? {
        let preferred = bindings.filter { $0.kind == preferredKind }
        return firstMatchingBinding(in: preferred, logicalNames: logicalNames, originalKeys: originalKeys, keyFragments: keyFragments)
            ?? firstMatchingBinding(in: bindings, logicalNames: logicalNames, originalKeys: originalKeys, keyFragments: keyFragments)
    }

    private static func firstMatchingBinding(
        in bindings: [ConnectorRuntimeProjection.EnvironmentBinding],
        logicalNames: Set<String>,
        originalKeys: Set<String>,
        keyFragments: [String]
    ) -> ConnectorRuntimeProjection.EnvironmentBinding? {
        let normalizedLogicalNames = Set(logicalNames.map { $0.lowercased() })
        let normalizedOriginalKeys = Set(originalKeys.map { $0.uppercased() })
        let normalizedFragments = keyFragments.map { $0.uppercased() }
        return bindings
            .sorted { $0.envKey < $1.envKey }
            .first { binding in
                let logicalName = binding.logicalName.lowercased()
                let originalKey = binding.originalKey.uppercased()
                return normalizedLogicalNames.contains(logicalName)
                    || normalizedOriginalKeys.contains(originalKey)
                    || normalizedFragments.contains { originalKey.contains($0) }
            }
    }

    private static func shellQuote(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func connectorSourcePointers(_ connectors: [Connector]) -> [PromptContextSourcePointer] {
        connectors.map { connector in
            PromptContextSourcePointer(label: "connector \(connector.name)", target: "\(connector.serviceType) \(connector.id.uuidString)")
        } + [PromptContextSourcePointer(label: "connector runtime manifest", target: "ASTRA_CONNECTORS environment")]
    }
}
