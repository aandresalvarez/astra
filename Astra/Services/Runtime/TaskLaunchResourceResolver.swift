import Foundation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

enum TaskLaunchResourceResolver {
    typealias GitCredentialContextProvider = (String, AgentTask, String, String) -> GitCredentialSandboxContext
    typealias GCloudExecutablePathProvider = (String, FileManager) -> String?

    static func resolve(
        task: AgentTask,
        runID: UUID?,
        runtime: AgentRuntimeID,
        phase: RunPhase,
        prompt: String,
        contextText: String,
        workspacePath: String,
        executionEnvironment: WorkspaceExecutionEnvironment? = nil,
        capabilityResolutionSnapshot: TaskCapabilityResolutionSnapshot? = nil,
        runtimePermissionGrants: [PermissionGrant] = [],
        permissionPolicy: PermissionPolicy = .autonomous,
        workspaceAccess: TaskExecutionResourceAccess = .exclusive,
        requiresWorkspaceConsultation: Bool = false,
        // Git common directories admission claimed exclusively. Both launch
        // paths pass them, with or without a durable request; `nil` is left
        // for callers that only preview a plan. See `restrictingGitWrites`.
        admittedWritableGitMetadataRoots: [String]? = nil,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileManager: FileManager = .default,
        connectorSecretStore: SecretStore = KeychainSecretStore(),
        gcloudExecutablePathProvider: GCloudExecutablePathProvider = defaultGCloudExecutablePath,
        gitCredentialContextProvider: GitCredentialContextProvider = defaultGitCredentialContext,
        // When the caller already ran this task through
        // AgentRuntimeLaunchRuntimeResolver.resolve() (the normal launch path),
        // pass its TaskRuntimeRequirementSet here so the GitHub
        // host-control-routing decision below (which governs whether native
        // git/gh credential projection is suppressed) reuses that single
        // derivation instead of independently re-deriving it from a second,
        // potentially different capability-scope capture. The two derivations
        // must agree — see Tests/HostControlRequirementDerivationConsistencyTests.swift.
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet? = nil,
        // The profile the launch resolved from this runtime's own executable.
        // Defaults to resolving it here rather than reading the static table,
        // which for Copilot is a guess about the installed binary.
        runtimeCapabilityProfile: AgentRuntimeCapabilityProfile? = nil
    ) -> TaskLaunchResourcePlan {
        let environment = executionEnvironment ?? DockerExecutionPlanner.resolveEnvironment(for: task)
        var hostPathGrants: [RuntimePathGrant] = []
        var containerMounts: [RuntimeContainerMountGrant] = []
        var environmentGrants: [RuntimeEnvironmentGrant] = []
        var credentialGrants: [RuntimeCredentialGrant] = []
        var providerRequirements: [RuntimeProviderRequirement] = []
        var controlPlaneResources: [RuntimeControlPlaneResource] = []
        var diagnostics: [RuntimeResourceDiagnostic] = []
        if requiresWorkspaceConsultation, workspaceAccess != .shared {
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .error,
                code: "consultation_requires_read_only_workspace",
                message: "Consult cannot start with writable workspace access.",
                repairAction: "Turn on the Execution Sandbox (Settings → Runtime) and turn off branch changes, automatic tests, and template hooks, or switch to Work."
            ))
        }
        let resolutionSnapshot = capabilityResolutionSnapshot ?? TaskCapabilityResolutionSnapshot.capture(
            for: task,
            providerLaunchContextText: contextText,
            runtime: runtime,
            secretStore: connectorSecretStore
        )
        let capabilityScope = resolutionSnapshot.providerLaunch
        // The persisted plan records what this run is wired with, so both
        // branches must mean the same thing: the *offered* set, which is what
        // actually gets attached. `hostControlTools` here would be the
        // required set, making the plan disagree with the run whenever a
        // caller passed a precomputed requirement set — and agree with it
        // when the caller did not, since `enabledToolNames` already offers.
        let offeredHostControlTools = precomputedRuntimeRequirements?.offeredHostControlTools
            ?? HostControlPlaneMCPProjection.enabledToolNames(
                task: task,
                environment: environment,
                contextText: contextText,
                capabilityScope: capabilityScope
            )
        let resolvedRuntimeProfile = runtimeCapabilityProfile
            ?? AgentRuntimeCapabilityProfileService.detectedProfile(for: runtime)
        // Offered says what the run *may* attach; it is not evidence that this
        // runtime can carry any of it. Recording a control-plane resource on a
        // runtime with no transport writes a route into the persisted plan that
        // nothing will ever serve — and the plan is what the policy manifest
        // and Run Activity read back when they tell the user how a connector
        // was reached.
        let deliversHostControlPlane = resolvedRuntimeProfile.canDeliverHostControlPlane
            || DockerWorkspaceMCPProjection.isEnabled(for: environment)
        let hostControlTools = deliversHostControlPlane ? offeredHostControlTools : []

        if case .invalid(let reason) = TaskWorktreeBinding.state(of: task) {
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .error,
                code: "worktree_binding_invalid",
                message: TaskWorktreeBinding.ValidationError.invalid(reason).localizedDescription,
                repairAction: "Choose a registered checkout or create a new task worktree."
            ))
        }
        appendWorkspacePathGrants(
            task: task,
            workspaceAccess: workspaceAccess,
            fileManager: fileManager,
            to: &hostPathGrants
        )
        appendAttachmentPathGrants(
            task: task,
            contextText: contextText,
            fileManager: fileManager,
            grants: &hostPathGrants,
            diagnostics: &diagnostics
        )
        appendRuntimePermissionGrants(
            runtimePermissionGrants,
            homeDirectoryPath: homeDirectoryPath,
            fileManager: fileManager,
            to: &hostPathGrants
        )

        let routesGitHubMetadataThroughHostControl = routesGitHubMetadataThroughHostControl(
            task: task,
            prompt: prompt,
            contextText: contextText,
            environment: environment,
            capabilityScope: capabilityScope,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements
        )
        // Ask publication stays behind ASTRA's typed review workflow even when
        // workspace commands are Docker-routed: the provider still runs on the
        // host, so Docker is not a credential boundary for that process.
        // Preserve the established Docker credential path for other explicit
        // Git operations (for example, an approved `git pull`) that ASTRA's
        // typed publication service does not own.
        let astraOwnsAskPublication = AskGitPullRequestWorkflowPolicy.isActive(
            task: task,
            permissionPolicy: permissionPolicy,
            contextText: [prompt, contextText].joined(separator: "\n")
        )
        // Native credentials are suppressed only for the operation ASTRA owns.
        // Other Ask-mode network Git commands still execute through the normal
        // approval path and must retain the credentials needed by private repos.
        let brokersNetworkGitThroughAstra = ExternalActionPolicy.asksUser(
            for: .gitPullRequestPublication,
            level: permissionPolicy.agentPolicyLevel
        ) && astraOwnsAskPublication
        let gitCredentialContext = routesGitHubMetadataThroughHostControl || brokersNetworkGitThroughAstra
            ? .empty
            : restrictingGitWrites(
                gitCredentialContextProvider(prompt, task, contextText, workspacePath),
                workspaceAccess: workspaceAccess,
                admittedWritableRoots: admittedWritableGitMetadataRoots
            )
        let gitResource = gitCredentialContext.isEmpty ? nil : RuntimeGitCredentialResource(
            readablePaths: uniquePaths(gitCredentialContext.readablePaths),
            writablePaths: uniquePaths(gitCredentialContext.writablePaths),
            transports: gitCredentialContext.transports.map(\.rawValue),
            diagnostics: gitCredentialContext.diagnostics
        )
        appendGitCredentialGrants(
            gitCredentialContext,
            hostPathGrants: &hostPathGrants,
            credentialGrants: &credentialGrants
        )
        appendRemoteWorkspaceGrants(
            task: task,
            homeDirectoryPath: homeDirectoryPath,
            fileManager: fileManager,
            hostPathGrants: &hostPathGrants,
            credentialGrants: &credentialGrants,
            providerRequirements: &providerRequirements,
            controlPlaneResources: &controlPlaneResources,
            diagnostics: &diagnostics
        )

        appendExecutionEnvironmentGrants(
            environment,
            shellRoute: resolvedRuntimeProfile.dockerWorkspaceShellRoute,
            task: task,
            runID: runID,
            fileManager: fileManager,
            hostPathGrants: &hostPathGrants,
            containerMounts: &containerMounts,
            environmentGrants: &environmentGrants,
            credentialGrants: &credentialGrants,
            providerRequirements: &providerRequirements,
            controlPlaneResources: &controlPlaneResources,
            diagnostics: &diagnostics
        )

        appendCapabilityGrants(
            task: task,
            contextText: contextText,
            capabilityScope: capabilityScope,
            connectorCredentialExposurePolicy: resolutionSnapshot.connectorCredentialExposurePolicy,
            connectorSecretStore: connectorSecretStore,
            hostControlTools: hostControlTools,
            runtimeCapabilityProfile: resolvedRuntimeProfile,
            routesGitHubMetadataThroughHostControl: routesGitHubMetadataThroughHostControl,
            executionEnvironment: environment,
            homeDirectoryPath: homeDirectoryPath,
            fileManager: fileManager,
            gcloudExecutablePathProvider: gcloudExecutablePathProvider,
            hostPathGrants: &hostPathGrants,
            providerRequirements: &providerRequirements,
            environmentGrants: &environmentGrants,
            credentialGrants: &credentialGrants,
            controlPlaneResources: &controlPlaneResources,
            diagnostics: &diagnostics
        )

        return TaskLaunchResourcePlan(
            taskID: task.id,
            runID: runID,
            runtime: runtime.rawValue,
            phase: phase,
            workspacePath: normalizedPath(workspacePath),
            executionEnvironmentID: environment.id,
            executionEnvironmentKind: environment.kind.rawValue,
            providerPlacement: environment.effectiveProviderPlacement.rawValue,
            workspaceCommandPlacement: environment.workspaceCommandPlacement,
            shellRoute: environment.shellRouteRecord(for: resolvedRuntimeProfile),
            hostPathGrants: uniqueHostPathGrants(hostPathGrants),
            containerMounts: uniqueContainerMounts(containerMounts),
            environmentGrants: uniqueEnvironmentGrants(environmentGrants),
            credentialGrants: uniqueCredentialGrants(credentialGrants),
            providerRequirements: uniqueProviderRequirements(providerRequirements),
            controlPlaneResources: uniqueControlPlaneResources(controlPlaneResources),
            diagnostics: diagnostics,
            gitCredential: gitResource
        )
    }

    /// Canonical read-approved sandbox paths from a one-run approval retry
    /// (`PermissionGrant.sandboxPath` with read access, validated the same way
    /// `RuntimeSandboxPathGrantPolicy` gates an approval request). Shared with
    /// `AgentRuntimeRunEnvironmentContext.prepare` so the prompt's read-only
    /// mount guidance is built from the identical source the launch-time
    /// contract uses — anything else risks the guidance advertising a
    /// container path that doesn't match what actually gets mounted.
    static func approvedSandboxReadablePaths(
        from grants: [PermissionGrant],
        homeDirectoryPath: String
    ) -> [String] {
        grants.compactMap { grant in
            guard case .sandboxPath(let path, let access) = grant,
                  access == "read",
                  case .eligible(let canonicalPath, _) = RuntimeSandboxPathGrantPolicy.evaluate(
                    path: path,
                    operation: .read,
                    homeDirectory: URL(fileURLWithPath: homeDirectoryPath, isDirectory: true)
                  ) else {
                return nil
            }
            return canonicalPath
        }
    }

    private static func appendRuntimePermissionGrants(
        _ grants: [PermissionGrant],
        homeDirectoryPath: String,
        fileManager: FileManager,
        to hostPathGrants: inout [RuntimePathGrant]
    ) {
        for canonicalPath in approvedSandboxReadablePaths(from: grants, homeDirectoryPath: homeDirectoryPath) {
            hostPathGrants.append(RuntimePathGrant(
                path: canonicalPath,
                access: .read,
                source: .sandboxApproval,
                reason: "User approved this sandbox path for the current run retry.",
                sensitivity: .normal,
                lifetime: .run,
                exists: fileManager.fileExists(atPath: canonicalPath)
            ))
        }
    }

    private static func routesGitHubMetadataThroughHostControl(
        task: AgentTask,
        prompt: String,
        contextText: String,
        environment: WorkspaceExecutionEnvironment,
        capabilityScope: TaskCapabilityPromptScope,
        precomputedRuntimeRequirements: TaskRuntimeRequirementSet?
    ) -> Bool {
        let hostControlGitHubAvailable = HostControlPlaneMCPProjection.enabledToolNames(
            task: task,
            environment: environment,
            contextText: contextText,
            capabilityScope: capabilityScope,
            precomputedRuntimeRequirements: precomputedRuntimeRequirements
        ).contains("github")
        return GitOperationIntentDetector.routesGitHubMetadataThroughHostControl(
            prompt: prompt,
            task: task,
            contextText: contextText,
            hostControlGitHubAvailable: hostControlGitHubAvailable
        )
    }

    static func defaultGitCredentialContext(
        prompt: String,
        task: AgentTask,
        contextText: String,
        workspacePath: String
    ) -> GitCredentialSandboxContext {
        GitCredentialContextResolver.runtimeSandboxContext(
            prompt: prompt,
            task: task,
            contextText: contextText,
            repositoryPath: workspacePath,
        )
    }

    private static func appendWorkspacePathGrants(
        task: AgentTask,
        workspaceAccess: TaskExecutionResourceAccess,
        fileManager: FileManager,
        to grants: inout [RuntimePathGrant]
    ) {
        guard let workspace = task.workspace else { return }
        // Write access follows the same roots admission claims: the code root
        // and the additional folders `TaskWorkspaceAccess` keeps writable.
        // Other workspace folders, such as a source checkout replaced by the
        // task's worktree, stay readable. A worktree binding that cannot be
        // verified grants no code root.
        let access = TaskWorkspaceAccess(task: task)
        let codeRoot = access.runtimeWritableCodeRoot.flatMap { existingPath($0, fileManager: fileManager) }
        let writable = Set(access.runtimeWritablePaths.compactMap {
            existingPath($0, fileManager: fileManager)
        } + [codeRoot].compactMap { $0 })
        var granted = Set<String>()
        for path in [workspace.primaryPath] + workspace.additionalPaths {
            guard let normalized = existingPath(path, fileManager: fileManager) else { continue }
            granted.insert(normalized)
            let mayWrite = workspaceAccess != .shared && writable.contains(normalized)
            grants.append(RuntimePathGrant(
                path: normalized,
                access: mayWrite ? .readWrite : .read,
                source: .workspace,
                reason: "Workspace path selected by the user.",
                sensitivity: .normal,
                lifetime: .workspace,
                exists: true
            ))
        }
        // A pinned worktree or isolation copy outside the configured folders
        // is still the run's claimed root. Without its own grant, a workspace
        // whose other folders are all read-only would read as a shared launch.
        if let codeRoot, !granted.contains(codeRoot) {
            grants.append(RuntimePathGrant(
                path: codeRoot,
                access: workspaceAccess == .shared ? .read : .readWrite,
                source: .workspace,
                reason: "Active code root for this task.",
                sensitivity: .normal,
                lifetime: .workspace,
                exists: true
            ))
        }
        // The shared Git directory is read; only what Git in this checkout
        // writes there is writable, never the source checkout's index.
        for path in access.runtimeWorktreeGitMetadataPaths {
            guard let normalized = existingPath(path, fileManager: fileManager) else { continue }
            grants.append(RuntimePathGrant(
                path: normalized,
                access: .read,
                source: .workspace,
                reason: "Git metadata shared by this task's worktree and its source repository.",
                sensitivity: .normal,
                lifetime: .task,
                exists: true
            ))
        }
        for path in access.runtimeWorktreeGitWritableMetadataPaths {
            guard let normalized = existingPath(path, fileManager: fileManager) else { continue }
            grants.append(RuntimePathGrant(
                path: normalized,
                access: workspaceAccess == .shared ? .read : .readWrite,
                source: .workspace,
                reason: "Git objects, refs, and this worktree's own index in its shared Git directory.",
                sensitivity: .normal,
                lifetime: .task,
                exists: true
            ))
        }
    }

    private static func appendAttachmentPathGrants(
        task: AgentTask,
        contextText: String,
        fileManager: FileManager,
        grants: inout [RuntimePathGrant],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        for path in task.inputs {
            appendInputPathGrant(
                rawPath: path,
                source: .taskInput,
                reason: "Task input selected by the user.",
                fileManager: fileManager,
                grants: &grants,
                diagnostics: &diagnostics
            )
        }

        for path in TaskAttachmentBlock.paths(in: contextText) {
            appendInputPathGrant(
                rawPath: path,
                source: .userAttachment,
                reason: "File attached by the user in the current message.",
                fileManager: fileManager,
                grants: &grants,
                diagnostics: &diagnostics
            )
        }
    }

    private static func appendInputPathGrant(
        rawPath: String,
        source: TaskLaunchResourceSource,
        reason: String,
        fileManager: FileManager,
        grants: inout [RuntimePathGrant],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        let stripped = TaskAttachmentBlock.stripPathDecorators(rawPath)
        guard !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let normalized = existingPath(stripped, fileManager: fileManager) else {
            // A pasted or dropped attachment lives in $TMPDIR, which macOS
            // purges after three days. The user cannot put that file back, so
            // blocking every provider on it would wedge the task for good; skip
            // the grant and say what happened instead. This covers message
            // attachments too: a durably queued follow-up can wait out the
            // purge, so "the current message" is not necessarily recent.
            if EphemeralComposerAttachment.isEphemeralPath(stripped) {
                diagnostics.append(RuntimeResourceDiagnostic(
                    severity: .warning,
                    code: "input_path_missing_ephemeral_attachment",
                    message: "ASTRA skipped a pasted attachment that macOS has already cleaned out of the temporary folder: \(stripped)",
                    repairAction: "Paste or attach the content again if this task still needs it, or remove the input from the task."
                ))
                return
            }
            grants.append(RuntimePathGrant(
                path: normalizedPath(stripped),
                access: .read,
                source: source,
                reason: reason,
                sensitivity: .normal,
                lifetime: .run,
                exists: false
            ))
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .error,
                code: "input_path_missing",
                message: "ASTRA could not establish the required read-only boundary because this input does not exist: \(stripped)",
                repairAction: "Attach the file again or move it back to the original path."
            ))
            return
        }
        grants.append(RuntimePathGrant(
            path: normalized,
            access: .read,
            source: source,
            reason: reason,
            sensitivity: .normal,
            lifetime: .run,
            exists: true
        ))
    }

    /// External Git metadata (a linked worktree's common directory) is
    /// writable only where admission claimed it exclusively. Claims are frozen
    /// at submission from the accepted turn, title, and goal, while this
    /// context also reads runtime context; without this projection a Git
    /// operation mentioned only at launch, or a shared read-only request,
    /// would write metadata that no claim serializes. Disallowed paths stay
    /// readable so inspection still works. A launch always passes its roots,
    /// derived from the fallback claim when it has no request
    /// (`TaskExecutionResourceClaimResolver.admittedWritableGitMetadataRoots`);
    /// `nil` keeps the detected context and is for plan previews only.
    static func restrictingGitWrites(
        _ context: GitCredentialSandboxContext,
        workspaceAccess: TaskExecutionResourceAccess,
        admittedWritableRoots: [String]?
    ) -> GitCredentialSandboxContext {
        guard !context.writablePaths.isEmpty else { return context }
        let roots = workspaceAccess == .shared ? [] : admittedWritableRoots?.map(canonicalGitPath)
        guard let roots else { return context }
        var restricted = context
        restricted.writablePaths = context.writablePaths.filter { path in
            let canonical = canonicalGitPath(path)
            return roots.contains { canonical == $0 || canonical.hasPrefix($0 + "/") }
        }
        let readOnly = context.writablePaths.filter { !restricted.writablePaths.contains($0) }
        guard !readOnly.isEmpty else { return context }
        restricted.readablePaths = uniquePaths(context.readablePaths + readOnly)
        restricted.diagnostics = context.diagnostics + ["git_metadata_write_not_admitted"]
        return restricted
    }

    private static func canonicalGitPath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func appendGitCredentialGrants(
        _ context: GitCredentialSandboxContext,
        hostPathGrants: inout [RuntimePathGrant],
        credentialGrants: inout [RuntimeCredentialGrant]
    ) {
        guard !context.isEmpty else { return }
        for path in context.readablePaths {
            hostPathGrants.append(RuntimePathGrant(
                path: normalizedPath(path),
                access: .read,
                source: .gitCredential,
                reason: "Git operation requires external Git config or credential context.",
                sensitivity: .credential,
                lifetime: .run,
                exists: true
            ))
        }
        for path in context.writablePaths {
            hostPathGrants.append(RuntimePathGrant(
                path: normalizedPath(path),
                access: .readWrite,
                source: .gitCredential,
                reason: "Git operation requires a writable external Git metadata path.",
                sensitivity: .credential,
                lifetime: .run,
                exists: true
            ))
        }
        if context.needsExternalCredentialAccess {
            credentialGrants.append(RuntimeCredentialGrant(
                label: context.transports.map(\.rawValue).joined(separator: ","),
                source: .gitCredential,
                reason: "Git operation may need host SSH, HTTPS, or cloud credential helpers.",
                projectedAsEnvironment: false,
                projectedAsFile: true
            ))
        }
    }

    private static func appendRemoteWorkspaceGrants(
        task: AgentTask,
        homeDirectoryPath: String,
        fileManager: FileManager,
        hostPathGrants: inout [RuntimePathGrant],
        credentialGrants: inout [RuntimeCredentialGrant],
        providerRequirements: inout [RuntimeProviderRequirement],
        controlPlaneResources: inout [RuntimeControlPlaneResource],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        guard task.workspace != nil else { return }
        let connections = LaunchSSHConnectionSnapshot.connections(for: task)
        guard !connections.isEmpty else { return }

        providerRequirements.append(RuntimeProviderRequirement(
            capability: "remote_workspace_ssh",
            source: .remoteWorkspace,
            reason: "Workspace has a configured remote SSH connection.",
            required: true
        ))
        controlPlaneResources.append(RuntimeControlPlaneResource(
            capability: "ssh",
            source: .remoteWorkspace,
            placement: "host_capability",
            readiness: .configured,
            reason: "Remote workspace commands use host SSH config, known_hosts, and identity files through ASTRA's launch-resource projection.",
            failureText: "Remote SSH is configured, but required host SSH resources may be missing.",
            repairAction: "Review the workspace SSH connection settings and local ~/.ssh files."
        ))

        let aliasConnections = connections.filter {
            !$0.configAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !aliasConnections.isEmpty {
            appendExistingRemoteWorkspacePathGrant(
                "~/.ssh/config",
                access: .read,
                reason: "Configured remote workspace SSH aliases require the user's SSH config.",
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager,
                hostPathGrants: &hostPathGrants,
                diagnostics: &diagnostics,
                missingCode: "ssh_config_missing"
            )
            appendRemoteWorkspaceProxyCommandGrants(
                aliases: aliasConnections.map(\.configAlias),
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager,
                hostPathGrants: &hostPathGrants,
                credentialGrants: &credentialGrants,
                diagnostics: &diagnostics
            )
        }

        let keyPaths = uniqueRawPaths(connections.map(\.keyPath).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })
        for keyPath in keyPaths {
            appendExistingRemoteWorkspacePathGrant(
                keyPath,
                access: .read,
                reason: "Configured remote workspace SSH connection declares this identity file.",
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager,
                hostPathGrants: &hostPathGrants,
                diagnostics: &diagnostics,
                missingCode: "ssh_identity_file_missing"
            )
        }

        for knownHosts in ["~/.ssh/known_hosts", "~/.ssh/known_hosts2"] {
            appendOptionalRemoteWorkspacePathGrant(
                knownHosts,
                access: .readWrite,
                reason: "OpenSSH may atomically update known-host entries for the configured remote workspace.",
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager,
                hostPathGrants: &hostPathGrants
            )
        }
        appendOptionalRemoteWorkspacePathGrant(
            "~/.ssh",
            access: .write,
            reason: "OpenSSH replaces known-host files through temporary files in the parent SSH directory.",
            homeDirectoryPath: homeDirectoryPath,
            fileManager: fileManager,
            hostPathGrants: &hostPathGrants
        )

        credentialGrants.append(RuntimeCredentialGrant(
            label: "Remote workspace SSH",
            source: .remoteWorkspace,
            reason: "Remote workspace commands use SSH config, identity files, and known-host metadata.",
            projectedAsEnvironment: false,
            projectedAsFile: true
        ))
    }

    private static func appendRemoteWorkspaceProxyCommandGrants(
        aliases: [String],
        homeDirectoryPath: String,
        fileManager: FileManager,
        hostPathGrants: inout [RuntimePathGrant],
        credentialGrants: inout [RuntimeCredentialGrant],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        guard let sshConfigPath = existingPath("~/.ssh/config", homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) else {
            return
        }
        let normalizedAliases = Set(aliases.map(normalizedSSHHostPatternComponent).filter { !$0.isEmpty })
        guard !normalizedAliases.isEmpty else { return }
        let aliasConfigs = normalizedAliases.sorted().map { alias in
            (
                alias,
                expandedSSHConfig(
                    at: sshConfigPath,
                    aliases: [alias],
                    homeDirectoryPath: homeDirectoryPath,
                    fileManager: fileManager
                )
            )
        }
        for includedPath in uniquePaths(aliasConfigs.flatMap { $0.1.includedPaths }) {
            hostPathGrants.append(RuntimePathGrant(
                path: includedPath,
                access: .read,
                source: .remoteWorkspace,
                reason: "Configured remote workspace SSH aliases include this SSH config file.",
                sensitivity: .credential,
                lifetime: .run,
                exists: true
            ))
        }

        var seenResolutionIdentities: Set<String> = []
        let executableResolutions = aliasConfigs.flatMap { alias, expandedConfig in
            sshProxyCommandExecutableResolutions(
                in: expandedConfig.text,
                aliases: [alias],
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager
            )
        }.filter { resolution in
            let identity = resolution.executablePath ?? "unresolved:\(resolution.unresolvedToken ?? "")"
            return seenResolutionIdentities.insert(identity).inserted
        }
        for resolution in executableResolutions {
            guard let executablePath = resolution.executablePath else {
                diagnostics.append(RuntimeResourceDiagnostic(
                    severity: .error,
                    code: "ssh_proxy_command_executable_unresolved",
                    message: "ASTRA could not resolve the SSH ProxyCommand executable: \(resolution.unresolvedToken ?? "missing executable").",
                    repairAction: "Install the ProxyCommand dependency or update the matching Host block to use an existing absolute, home-relative, or supported PATH executable."
                ))
                continue
            }
            guard case .eligible = RuntimeSandboxPathGrantPolicy.evaluate(
                path: executablePath,
                operation: .read,
                homeDirectory: URL(fileURLWithPath: homeDirectoryPath, isDirectory: true)
            ) else {
                diagnostics.append(RuntimeResourceDiagnostic(
                    severity: .error,
                    code: "ssh_proxy_command_executable_protected",
                    message: "ASTRA will not implicitly project this SSH ProxyCommand executable because it is in a protected location.",
                    repairAction: "Move the helper to a non-sensitive tool directory or select an explicit supported remote-access capability."
                ))
                continue
            }
            if isGCloudExecutablePath(executablePath) {
                appendHostGCloudCredentialGrant(
                    homeDirectoryPath: homeDirectoryPath,
                    fileManager: fileManager,
                    executablePath: executablePath,
                    source: .remoteWorkspace,
                    missingConfigMessage: "Remote workspace SSH ProxyCommand uses gcloud/IAP, but ASTRA could not find the local gcloud config directory.",
                    configGrantReason: "Remote workspace SSH ProxyCommand uses local gcloud authentication and may refresh tokens during IAP tunnel calls.",
                    executableGrantReason: "Remote workspace SSH ProxyCommand uses the local gcloud/IAP CLI installation.",
                    hostPathGrants: &hostPathGrants,
                    credentialGrants: &credentialGrants,
                    diagnostics: &diagnostics
                )
            } else {
                hostPathGrants.append(RuntimePathGrant(
                    path: executablePath,
                    access: .read,
                    source: .remoteWorkspace,
                    reason: "Remote workspace SSH ProxyCommand uses this local executable.",
                    sensitivity: .normal,
                    lifetime: .run,
                    exists: true
                ))
            }
        }
    }

    private struct ProxyCommandExecutableResolution {
        var executablePath: String?
        var unresolvedToken: String?
    }

    private struct ExpandedSSHConfig {
        var text: String
        var includedPaths: [String]
    }

    /// Expands `Include` directives into a flattened synthetic config, but only
    /// for `Include` lines whose enclosing `Host`/`Match` scope actually
    /// applies to one of `aliases` — mirroring OpenSSH, which only processes an
    /// `Include` when the block it appears in matches the host being resolved.
    /// Without this, an `Include` nested under an unrelated `Host` block would
    /// still be spliced in, over-granting read access to unrelated SSH config
    /// files and letting a ProxyCommand that would never apply to `aliases`
    /// reach the resolver below.
    private static func expandedSSHConfig(
        at path: String,
        aliases: Set<String>,
        homeDirectoryPath: String,
        fileManager: FileManager,
        depth: Int = 0,
        visited: Set<String> = []
    ) -> ExpandedSSHConfig {
        guard depth < 8,
              !visited.contains(path),
              let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return ExpandedSSHConfig(text: "", includedPaths: [])
        }
        var visited = visited
        visited.insert(path)
        var lines: [String] = []
        var includedPaths: [String] = []
        // Unscoped lines (before any `Host`/`Match` line) apply to every
        // alias, matching `sshProxyCommandExecutableResolutions`'s handling of
        // the same file once flattened.
        var matchingAliases = aliases
        for rawLine in content.components(separatedBy: .newlines) {
            let line = uncommentedSSHConfigLine(rawLine)
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true) { $0.isWhitespace }
            let directive = parts.first?.lowercased()
            let value = parts.count > 1 ? String(parts[1]) : ""

            if directive == "host" {
                matchingAliases = sshHostPatterns(value, matchingAliasesIn: aliases)
                lines.append(rawLine)
                continue
            }
            if directive == "match" {
                // Conservative: `Match` criteria aren't evaluated here, so
                // treat the block as not applying to any alias rather than
                // risk expanding an Include that shouldn't apply.
                matchingAliases = []
                lines.append(rawLine)
                continue
            }
            guard directive == "include" else {
                lines.append(rawLine)
                continue
            }
            guard !matchingAliases.isEmpty else {
                // This Include sits in a Host/Match block that doesn't match
                // any requested alias — OpenSSH would never load it while
                // resolving these aliases, so don't splice it in.
                continue
            }
            let patterns = shellTokens(in: value) ?? []
            for pattern in patterns {
                for includePath in sshIncludePaths(
                    pattern,
                    homeDirectoryPath: homeDirectoryPath,
                    fileManager: fileManager
                ) where !visited.contains(includePath) {
                    let nested = expandedSSHConfig(
                        at: includePath,
                        aliases: matchingAliases,
                        homeDirectoryPath: homeDirectoryPath,
                        fileManager: fileManager,
                        depth: depth + 1,
                        visited: visited
                    )
                    includedPaths.append(includePath)
                    includedPaths.append(contentsOf: nested.includedPaths)
                    lines.append(nested.text)
                    // An included file is parsed in place, then OpenSSH
                    // resumes the parent Host scope. The flattened config
                    // needs an explicit marker so nested Host/Match lines do
                    // not leak into directives that follow this Include.
                    lines.append("Host \(matchingAliases.sorted().joined(separator: " "))")
                }
            }
        }
        return ExpandedSSHConfig(
            text: lines.joined(separator: "\n"),
            includedPaths: uniquePaths(includedPaths)
        )
    }

    private static func sshIncludePaths(
        _ rawPattern: String,
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> [String] {
        var pattern = expandPath(
            expandProxyCommandHomePath(rawPattern, homeDirectoryPath: homeDirectoryPath),
            homeDirectoryPath: homeDirectoryPath
        )
        if !pattern.hasPrefix("/") {
            pattern = (homeDirectoryPath as NSString)
                .appendingPathComponent(".ssh/\(pattern)")
        }
        let directory = (pattern as NSString).deletingLastPathComponent
        let filenamePattern = (pattern as NSString).lastPathComponent
        guard !directory.contains("*"), !directory.contains("?"),
              let entries = try? fileManager.contentsOfDirectory(atPath: directory) else {
            return existingPath(pattern, fileManager: fileManager).map { [$0] } ?? []
        }
        let escaped = NSRegularExpression.escapedPattern(for: filenamePattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        guard let regex = try? NSRegularExpression(pattern: "^\(escaped)$") else { return [] }
        return entries.sorted().compactMap { entry in
            let range = NSRange(entry.startIndex..<entry.endIndex, in: entry)
            guard regex.firstMatch(in: entry, range: range) != nil else { return nil }
            return existingPath((directory as NSString).appendingPathComponent(entry), fileManager: fileManager)
        }
    }

    private static func sshProxyCommandExecutableResolutions(
        in sshConfig: String,
        aliases: [String],
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> [ProxyCommandExecutableResolution] {
        let normalizedAliases = Set(aliases.map(normalizedSSHHostPatternComponent).filter { !$0.isEmpty })
        guard !normalizedAliases.isEmpty else { return [] }

        var matchingAliases = normalizedAliases
        var assignedAliases: Set<String> = []
        var resolutions: [ProxyCommandExecutableResolution] = []
        for rawLine in sshConfig.components(separatedBy: .newlines) {
            let line = uncommentedSSHConfigLine(rawLine)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true) { $0.isWhitespace }
            guard let directive = parts.first?.lowercased() else { continue }
            let value = parts.count > 1 ? String(parts[1]) : ""

            if directive == "host" {
                matchingAliases = sshHostPatterns(value, matchingAliasesIn: normalizedAliases)
                continue
            }
            if directive == "match" {
                matchingAliases = []
                continue
            }
            let unassignedMatches = matchingAliases.subtracting(assignedAliases)
            guard !unassignedMatches.isEmpty, directive == "proxycommand" else { continue }
            assignedAliases.formUnion(unassignedMatches)
            guard value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" else {
                continue
            }
            resolutions.append(resolveProxyCommandExecutable(
                in: value,
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager
            ))
        }
        var seen: Set<String> = []
        return resolutions.filter { resolution in
            let identity = resolution.executablePath ?? "unresolved:\(resolution.unresolvedToken ?? "")"
            return seen.insert(identity).inserted
        }
    }

    private static func uncommentedSSHConfigLine(_ rawLine: String) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        for char in rawLine {
            if escaped {
                result.append(char)
                escaped = false
                continue
            }
            if char == "\\" {
                result.append(char)
                escaped = true
                continue
            }
            if let activeQuote = quote {
                if char == activeQuote { quote = nil }
                result.append(char)
                continue
            }
            if char == "\"" || char == "'" {
                quote = char
                result.append(char)
                continue
            }
            if char == "#" { break }
            result.append(char)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sshHostPatterns(
        _ rawPatterns: String,
        matchingAliasesIn aliases: Set<String>
    ) -> Set<String> {
        let patterns = rawPatterns.split(whereSeparator: \.isWhitespace).map(String.init)
        return Set(aliases.filter { alias in
            var matchedPositive = false
            for rawPattern in patterns {
                var pattern = rawPattern
                let negated = pattern.hasPrefix("!")
                if negated { pattern.removeFirst() }
                guard !pattern.isEmpty, sshHostPattern(pattern, matches: alias) else { continue }
                if negated { return false }
                matchedPositive = true
            }
            return matchedPositive
        })
    }

    private static func sshHostPattern(_ pattern: String, matches alias: String) -> Bool {
        let normalizedPattern = normalizedSSHHostPatternComponent(pattern)
        if normalizedPattern == "*" { return true }
        if !normalizedPattern.contains("*"), !normalizedPattern.contains("?") {
            return normalizedPattern == alias
        }
        let escaped = NSRegularExpression.escapedPattern(for: normalizedPattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        guard let regex = try? NSRegularExpression(pattern: "^\(escaped)$") else {
            return false
        }
        let range = NSRange(alias.startIndex..<alias.endIndex, in: alias)
        return regex.firstMatch(in: alias, range: range) != nil
    }

    private static func normalizedSSHHostPatternComponent(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func shellTokens(in command: String) -> [String]? {
        var tokens: [String] = []
        var token = ""
        var quote: Character?
        var escaped = false
        for char in command {
            if escaped {
                token.append(char)
                escaped = false
                continue
            }
            if char == "\\" {
                escaped = true
                continue
            }
            if let activeQuote = quote {
                if char == activeQuote {
                    quote = nil
                } else {
                    token.append(char)
                }
                continue
            }
            if char == "\"" || char == "'" {
                quote = char
                continue
            }
            if char.isWhitespace {
                if !token.isEmpty {
                    tokens.append(token)
                    token = ""
                }
                continue
            }
            token.append(char)
        }
        guard quote == nil, !escaped else { return nil }
        if !token.isEmpty { tokens.append(token) }
        return tokens
    }

    private static func resolveProxyCommandExecutable(
        in command: String,
        homeDirectoryPath: String,
        fileManager: FileManager,
        recursionDepth: Int = 0
    ) -> ProxyCommandExecutableResolution {
        guard let tokens = shellTokens(in: command), !tokens.isEmpty else {
            return ProxyCommandExecutableResolution(executablePath: nil, unresolvedToken: "invalid command syntax")
        }

        var index = 0
        skipEnvironmentAssignments(in: tokens, index: &index)
        while index < tokens.count {
            let wrapper = (tokens[index] as NSString).lastPathComponent.lowercased()
            switch wrapper {
            case "exec":
                index += 1
                skipEnvironmentAssignments(in: tokens, index: &index)
            case "command":
                index += 1
                guard skipCommandOptions(in: tokens, index: &index) else {
                    let token = index < tokens.count ? tokens[index] : "command wrapper without executable"
                    return ProxyCommandExecutableResolution(
                        executablePath: nil,
                        unresolvedToken: token
                    )
                }
                skipEnvironmentAssignments(in: tokens, index: &index)
            case "env":
                index += 1
                guard skipEnvironmentOptionsAndAssignments(in: tokens, index: &index) else {
                    let token = index < tokens.count ? tokens[index] : "env wrapper without executable"
                    return ProxyCommandExecutableResolution(executablePath: nil, unresolvedToken: token)
                }
            default:
                let token = tokens[index]
                if recursionDepth < 4,
                   ["sh", "bash", "zsh", "dash"].contains(wrapper),
                   let commandIndex = tokens[(index + 1)...].firstIndex(of: "-c"),
                   commandIndex + 1 < tokens.count {
                    return resolveProxyCommandExecutable(
                        in: tokens[commandIndex + 1],
                        homeDirectoryPath: homeDirectoryPath,
                        fileManager: fileManager,
                        recursionDepth: recursionDepth + 1
                    )
                }
                let expandedToken = expandProxyCommandHomePath(token, homeDirectoryPath: homeDirectoryPath)
                let executablePath = resolveProxyCommandExecutableToken(
                    expandedToken,
                    homeDirectoryPath: homeDirectoryPath,
                    fileManager: fileManager
                )
                return ProxyCommandExecutableResolution(
                    executablePath: executablePath,
                    unresolvedToken: executablePath == nil ? token : nil
                )
            }
        }
        return ProxyCommandExecutableResolution(executablePath: nil, unresolvedToken: "wrapper without executable")
    }

    private static func skipEnvironmentAssignments(in tokens: [String], index: inout Int) {
        while index < tokens.count, isEnvironmentAssignment(tokens[index]) {
            index += 1
        }
    }

    private static func isEnvironmentAssignment(_ token: String) -> Bool {
        guard let equalsIndex = token.firstIndex(of: "=") else { return false }
        let name = token[..<equalsIndex]
        guard let first = name.first, first == "_" || first.isLetter else { return false }
        return name.dropFirst().allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    private static func skipCommandOptions(in tokens: [String], index: inout Int) -> Bool {
        while index < tokens.count {
            let token = tokens[index]
            if token == "--" {
                index += 1
                return index < tokens.count
            }
            guard token == "-p" else { return !token.hasPrefix("-") }
            index += 1
        }
        return false
    }

    private static func skipEnvironmentOptionsAndAssignments(
        in tokens: [String],
        index: inout Int
    ) -> Bool {
        while index < tokens.count {
            let token = tokens[index]
            if isEnvironmentAssignment(token) {
                index += 1
                continue
            }
            if token == "--" {
                index += 1
                return index < tokens.count
            }
            if ["-i", "--ignore-environment", "-0", "--null"].contains(token) {
                index += 1
                continue
            }
            if token == "-u" || token == "--unset" || token == "-C" || token == "--chdir" {
                guard index + 1 < tokens.count else { return false }
                index += 2
                continue
            }
            if token.hasPrefix("--unset=") || token.hasPrefix("--chdir=") {
                index += 1
                continue
            }
            return !token.hasPrefix("-")
        }
        return false
    }

    private static func expandProxyCommandHomePath(
        _ token: String,
        homeDirectoryPath: String
    ) -> String {
        for prefix in ["$HOME", "${HOME}"] where token == prefix || token.hasPrefix("\(prefix)/") {
            return homeDirectoryPath + String(token.dropFirst(prefix.count))
        }
        return token
    }

    private static func resolveProxyCommandExecutableToken(
        _ token: String,
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> String? {
        if token.contains("/") || token.hasPrefix("~") {
            return existingPath(token, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager)
        }
        for directory in proxyCommandExecutableSearchDirectories(homeDirectoryPath: homeDirectoryPath) {
            let candidate = (directory as NSString).appendingPathComponent(token)
            if let executable = existingPath(candidate, fileManager: fileManager) {
                return executable
            }
        }
        return nil
    }

    private static func proxyCommandExecutableSearchDirectories(homeDirectoryPath: String) -> [String] {
        uniquePaths([
            (homeDirectoryPath as NSString).appendingPathComponent("google-cloud-sdk/bin"),
            RuntimePathResolver.googleCloudSDKBin,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ])
    }

    private static func appendExecutionEnvironmentGrants(
        _ environment: WorkspaceExecutionEnvironment,
        shellRoute: DockerWorkspaceShellRoute?,
        task: AgentTask,
        runID: UUID?,
        fileManager: FileManager,
        hostPathGrants: inout [RuntimePathGrant],
        containerMounts: inout [RuntimeContainerMountGrant],
        environmentGrants: inout [RuntimeEnvironmentGrant],
        credentialGrants: inout [RuntimeCredentialGrant],
        providerRequirements: inout [RuntimeProviderRequirement],
        controlPlaneResources: inout [RuntimeControlPlaneResource],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        guard environment.isContainerized else { return }
        providerRequirements.append(RuntimeProviderRequirement(
            capability: environment.workspaceCommandsRunInsideContainer ? "docker_workspace_executor" : "docker_provider_runtime",
            source: .dockerEnvironment,
            reason: "Task is pinned to a Docker execution environment.",
            required: true
        ))
        if environment.workspaceCommandsRunInsideContainer,
           environment.effectiveProviderPlacement == .host {
            providerRequirements.append(RuntimeProviderRequirement(
                capability: "host_control_plane_capabilities",
                source: .controlPlane,
                reason: "Provider stays host-managed while project shell commands run inside the Docker workspace executor.",
                required: true
            ))
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .info,
                code: "mixed_runtime_routing",
                message: "Workspace commands are routed to Docker; host control-plane actions must use ASTRA-exposed capabilities instead of native provider Bash.",
                repairAction: "Enable the relevant capability, such as GitHub, Jira, Google Cloud, SSH, or Browser, when this task needs host credentials or host services."
            ))
            controlPlaneResources.append(RuntimeControlPlaneResource(
                capability: "host_control_plane",
                source: .controlPlane,
                placement: "host_capabilities",
                readiness: .configured,
                reason: "Provider reasoning stays on host while project shell commands run in Docker.",
                failureText: "A host control-plane action was requested but no matching ASTRA capability was connected.",
                repairAction: "Enable or repair the specific GitHub, Jira, Google Cloud, SSH, Browser, or Keychain capability required by the task."
            ))
        }
        if environment.workspaceCommandsRunInsideContainer {
            controlPlaneResources.append(RuntimeControlPlaneResource(
                capability: "docker_workspace_shell",
                source: .dockerEnvironment,
                placement: shellRoute == .commandLine ? "docker_workspace_cli_relay" : "docker_workspace_mcp",
                readiness: shellRoute != nil ? .ready : .unavailable,
                reason: shellRoute == .commandLine
                    ? "Project shell commands for this task go to its container through the astra-workspace command."
                    : "Project shell commands for this task are routed through ASTRA's Docker workspace MCP tools.",
                failureText: shellRoute != nil
                    ? nil
                    : "The selected runtime cannot route workspace shell commands through ASTRA's Docker executor.",
                repairAction: shellRoute != nil
                    ? nil
                    : "Choose another runtime for this task, or run project commands on Host."
            ))
        }

        if DockerWorkspaceMCPProjection.isEnabled(for: environment),
           let dockerConfigDirectory = TaskDockerClientDirectory.prepare(for: task, runID: runID) {
            // Over the command relay ASTRA starts Docker itself, outside the
            // sandbox, so the run gets no say in that client's settings.
            if shellRoute != .commandLine {
                hostPathGrants.append(RuntimePathGrant(
                    path: normalizedPath(dockerConfigDirectory),
                    access: .readWrite,
                    source: .dockerEnvironment,
                    reason: "ASTRA's Docker workspace helper uses an ASTRA-managed Docker client config instead of the user's ~/.docker/config.json.",
                    sensitivity: .normal,
                    lifetime: .run,
                    exists: true
                ))
            }
            environmentGrants.append(RuntimeEnvironmentGrant(
                key: "DOCKER_CONFIG",
                source: .dockerEnvironment,
                reason: "ASTRA's Docker workspace helper points Docker CLI at ASTRA's task-scoped client config.",
                sensitivity: .normal,
                valueProjected: true
            ))
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .info,
                code: "docker_client_config_task_scoped",
                message: "Docker workspace commands use an ASTRA-managed Docker client config; the real ~/.docker/config.json is not projected to the provider sandbox.",
                repairAction: nil
            ))
        }

        for mount in environment.mounts {
            containerMounts.append(RuntimeContainerMountGrant(
                hostPath: mount.hostPath,
                containerPath: mount.containerPath,
                access: mount.access.rawValue,
                role: mount.role.rawValue
            ))
        }

        for projection in environment.effectiveCredentialProjections {
            containerMounts.append(RuntimeContainerMountGrant(
                hostPath: projection.hostPath,
                containerPath: projection.containerPath,
                access: projection.access.rawValue,
                role: ExecutionEnvironmentMountRole.credential.rawValue
            ))
            credentialGrants.append(RuntimeCredentialGrant(
                label: projection.displayName,
                source: .dockerCredential,
                reason: "Docker workspace credential projection configured for this environment.",
                projectedAsEnvironment: !projection.environment.isEmpty,
                projectedAsFile: true
            ))
            for key in projection.environment.keys.sorted() {
                environmentGrants.append(RuntimeEnvironmentGrant(
                    key: key,
                    source: .dockerCredential,
                    reason: "Docker credential projection exposes this environment key inside container commands.",
                    sensitivity: .cloudAuth,
                    valueProjected: true
                ))
            }
        }

        if environment.effectiveCredentialProjections.isEmpty {
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .info,
                code: "docker_no_credential_projection",
                message: "Docker environment has no credential projection configured.",
                repairAction: "Open the container row of the Environment box to connect credentials if this task needs them."
            ))
        }
    }

    private static func appendCapabilityGrants(
        task: AgentTask,
        contextText: String,
        capabilityScope: TaskCapabilityPromptScope,
        connectorCredentialExposurePolicy: ConnectorRuntimeProjection.CredentialExposurePolicy,
        connectorSecretStore: SecretStore,
        hostControlTools: [String],
        runtimeCapabilityProfile: AgentRuntimeCapabilityProfile,
        routesGitHubMetadataThroughHostControl: Bool,
        executionEnvironment: WorkspaceExecutionEnvironment,
        homeDirectoryPath: String,
        fileManager: FileManager,
        gcloudExecutablePathProvider: GCloudExecutablePathProvider,
        hostPathGrants: inout [RuntimePathGrant],
        providerRequirements: inout [RuntimeProviderRequirement],
        environmentGrants: inout [RuntimeEnvironmentGrant],
        credentialGrants: inout [RuntimeCredentialGrant],
        controlPlaneResources: inout [RuntimeControlPlaneResource],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        let hostControlPlacement = runtimeCapabilityProfile.usesHostControlCLIRelay
            ? "host_control_cli_broker"
            : "host_control_mcp_broker"
        // This plan is a durable record of what the launch attached, so the two
        // browser tiers cannot collapse into one entry. Attachment is
        // reachability-wide — an enabled browser tool, or a Shelf that is simply
        // open, on a turn that never mentioned a browser — while only
        // `requiresBrowserBridge` is the turn actually asking for a browser.
        // Recording the offered tier as `required: true` made Run Activity
        // assert a required, configured resource on runs where the adapter had
        // dropped the bridge for lack of a transport, which is the run contract
        // describing a route the process never received.
        let browserBridgeAttached = capabilityScope.exposesBrowserBridge ||
            TaskCapabilityResolver.shouldExposeBrowserBridge(for: task, contextText: contextText)
        // Narration alone makes it required. `shouldExposeBrowserBridge` is true
        // whenever the Shelf is open at all, so deriving "required" from it
        // re-collapses the two tiers one line after separating them.
        let browserBridgeRequired = capabilityScope.requiresBrowserBridge
        let browserBridgeDeliverable = BrowserBridgeRuntimeLaunchGuard.canCarryBridge(
            runtime: runtimeCapabilityProfile.runtime,
            mcpToolSupported: runtimeCapabilityProfile.canDeliverBrowserBridgeMCPTool
        )
        if browserBridgeRequired || (browserBridgeAttached && browserBridgeDeliverable) {
            providerRequirements.append(RuntimeProviderRequirement(
                capability: "browser_bridge",
                source: .browser,
                reason: browserBridgeRequired
                    ? "Task context requires access to ASTRA's browser bridge."
                    : "The browser bridge is enabled for this task and attached to the run, though this turn did not ask for it.",
                required: browserBridgeRequired
            ))
            controlPlaneResources.append(RuntimeControlPlaneResource(
                capability: "browser_bridge",
                source: .browser,
                placement: "host_capability",
                readiness: .configured,
                reason: "Browser tasks use ASTRA's host browser bridge instead of provider-native shell.",
                failureText: "Browser access was requested but the browser bridge is not available to this runtime.",
                repairAction: "Enable the Browser capability or choose a provider runtime with browser bridge support."
            ))
        }

        if routesGitHubMetadataThroughHostControl {
            providerRequirements.append(RuntimeProviderRequirement(
                capability: "github",
                source: .controlPlane,
                reason: "GitHub metadata/API intent is routed through ASTRA's host control plane.",
                required: true
            ))
            controlPlaneResources.append(RuntimeControlPlaneResource(
                capability: "github",
                source: .controlPlane,
                placement: hostControlPlacement,
                readiness: .configured,
                reason: "GitHub metadata/API work uses ASTRA's host control-plane GitHub route instead of provider-native Git or gh credentials.",
                failureText: "GitHub metadata/API work was requested, but no GitHub host-control route was available to the provider.",
                repairAction: "Use a runtime that can attach ASTRA host tools."
            ))
        }

        let hasGCloudConnector = capabilityScope.reachableConnectors.contains { connector in
            let normalized = connector.serviceType
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return normalized == "gcloud" ||
                normalized == "google_cloud" ||
                normalized == "googlecloud" ||
                normalized == "gcp"
        }
        if hasGCloudConnector {
            appendGoogleCloudControlPlaneResource(
                executionEnvironment: executionEnvironment,
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager,
                controlPlaneResources: &controlPlaneResources
            )
        }
        if hasGCloudConnector, !executionEnvironment.isContainerized {
            appendHostGCloudCredentialGrant(
                homeDirectoryPath: homeDirectoryPath,
                fileManager: fileManager,
                executablePath: gcloudExecutablePathProvider(homeDirectoryPath, fileManager),
                hostPathGrants: &hostPathGrants,
                credentialGrants: &credentialGrants,
                diagnostics: &diagnostics
            )
        }

        // Reachable, not narrated: this loop wires environment, control-plane
        // resources and credential grants. Omitting a connector here does not
        // make the run tidier, it makes the connector unusable — and the
        // credential side stays gated by `connectorCredentialExposurePolicy`,
        // which is built from approved grants, so a connector without an
        // approval still projects config and still prompts for its secret.
        let narratedConnectorIDs = Set(capabilityScope.connectors.map(\.id))
        for connector in capabilityScope.reachableConnectors {
            let normalizedServiceType = connector.serviceType
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let connectorHostControlTool = HostControlPlaneMCPProjection.connectorToolName(
                normalizedServiceType
            )
            let routesConnectorThroughHostControl = connectorHostControlTool
                .map(hostControlTools.contains) == true
            // Matches `BrokeredConnectorEnvironment`: the launch environment
            // withholds a brokered credential whether or not the tool reached
            // this runtime, so the plan must not promise one either.
            let brokerOwnsConnectorConfiguration = HostControlPlaneMCPProjection
                .brokerOwnsConnectorConfiguration(normalizedServiceType)
            if routesConnectorThroughHostControl {
                appendConnectorControlPlaneResource(
                    connector,
                    placement: hostControlPlacement,
                    controlPlaneResources: &controlPlaneResources
                )
            }
            // The loop is reachability-wide, but `required` is a narration
            // question. A connector this turn never mentioned is wired so it
            // *can* be used; consumers that read `required` to pick a runtime
            // or fail a launch must not treat it as something the turn cannot
            // proceed without.
            let connectorIsNarrated = narratedConnectorIDs.contains(connector.id)
            providerRequirements.append(RuntimeProviderRequirement(
                capability: "connector:\(connector.serviceType)",
                source: routesConnectorThroughHostControl ? .controlPlane : .connector,
                reason: routesConnectorThroughHostControl
                    ? "\(connector.name) is delivered through ASTRA's host control plane."
                    : "Task capability scope includes connector \(connector.name).",
                required: connectorIsNarrated
            ))
            guard !brokerOwnsConnectorConfiguration else { continue }

            let bindings = ConnectorRuntimeProjection(
                connectors: [connector],
                secretStore: connectorSecretStore,
                credentialExposurePolicy: connectorCredentialExposurePolicy
            ).environmentBindings()
            for binding in bindings {
                switch binding.kind {
                case .credential:
                    credentialGrants.append(RuntimeCredentialGrant(
                        label: binding.credentialLabel
                            ?? ConnectorRuntimeProjection.credentialLabel(
                                for: connector,
                                key: binding.originalKey
                            ),
                        source: .connector,
                        reason: "An approved connector credential is projected for \(connector.name).",
                        projectedAsEnvironment: true,
                        projectedAsFile: false
                    ))
                    environmentGrants.append(RuntimeEnvironmentGrant(
                        key: binding.envKey,
                        source: .connector,
                        reason: "An approved connector credential is projected through the runtime environment.",
                        sensitivity: .credential,
                        valueProjected: true
                    ))
                case .config:
                    environmentGrants.append(RuntimeEnvironmentGrant(
                        key: binding.envKey,
                        source: .connector,
                        reason: "Connector configuration is projected through the runtime environment.",
                        sensitivity: .normal,
                        valueProjected: true
                    ))
                }
            }
        }
        appendSkillControlPlaneResources(
            skills: capabilityScope.behaviorSkills,
            localTools: capabilityScope.reachableLocalTools,
            controlPlaneResources: &controlPlaneResources
        )
    }

    private static func appendGoogleCloudControlPlaneResource(
        executionEnvironment: WorkspaceExecutionEnvironment,
        homeDirectoryPath: String,
        fileManager: FileManager,
        controlPlaneResources: inout [RuntimeControlPlaneResource]
    ) {
        let hostADCPath = ExecutionEnvironmentCredentialProjection
            .defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
        let hostCredentialExists = existingPath(hostADCPath, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) != nil
        let hasDockerProjection = executionEnvironment
            .effectiveCredentialProjections
            .contains { $0.id == ExecutionEnvironmentCredentialProjection.gcpADCID }
        let readiness: RuntimeControlPlaneResource.Readiness
        let failureText: String?
        let repairAction: String?
        if executionEnvironment.isContainerized {
            readiness = hasDockerProjection && hostCredentialExists ? .ready : .missing
            failureText = readiness == .ready
                ? nil
                : "Google Cloud is required, but local Application Default Credentials are not connected to this Docker environment."
            repairAction = readiness == .ready
                ? nil
                : "Connect Google Cloud in the container row of the Environment box before retrying the task."
        } else {
            readiness = hostCredentialExists ? .ready : .missing
            failureText = readiness == .ready
                ? nil
                : "Google Cloud is required, but local gcloud Application Default Credentials were not found."
            repairAction = readiness == .ready
                ? nil
                : "Run gcloud auth application-default login, then retry the task."
        }
        controlPlaneResources.append(RuntimeControlPlaneResource(
            capability: "google_cloud",
            source: .connector,
            placement: executionEnvironment.isContainerized ? "docker_credential_projection" : "host_capability",
            readiness: readiness,
            reason: "Google Cloud tasks use ASTRA-managed gcloud/ADC resources instead of provider-improvised host Bash.",
            failureText: failureText,
            repairAction: repairAction
        ))
    }

    private static func appendConnectorControlPlaneResource(
        _ connector: Connector,
        placement: String,
        controlPlaneResources: inout [RuntimeControlPlaneResource]
    ) {
        let service = normalizedServiceType(connector.serviceType)
        let capability: String
        switch service {
        case "jira":
            capability = "jira"
        case "github", "gh":
            capability = "github"
        case "gcloud", "google_cloud", "googlecloud", "gcp":
            capability = "google_cloud"
        default:
            capability = "connector:\(service.isEmpty ? connector.name : service)"
        }
        let declaredCredentials = connector.credentialKeys
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        controlPlaneResources.append(RuntimeControlPlaneResource(
            capability: capability,
            source: .connector,
            placement: placement,
            readiness: .configured,
            reason: "Connector \(connector.name) is exposed through ASTRA's host capability layer.",
            failureText: nil,
            repairAction: declaredCredentials.isEmpty
                ? nil
                : "ASTRA validates Keychain values for \(declaredCredentials.joined(separator: ", ")) during launch preflight; repair them in Manage Capabilities if preflight reports them missing."
        ))
    }

    private static func appendSkillControlPlaneResources(
        skills: [Skill],
        localTools: [LocalTool],
        controlPlaneResources: inout [RuntimeControlPlaneResource]
    ) {
        let searchable = (skills.map { "\($0.name) \($0.skillDescription)" }
            + localTools.map { "\($0.name) \($0.command) \($0.toolDescription)" })
            .joined(separator: " ")
            .lowercased()

        if searchable.contains("github") || searchable.contains(" gh ") {
            controlPlaneResources.append(RuntimeControlPlaneResource(
                capability: "github",
                source: .controlPlane,
                placement: "host_capability",
                readiness: .configured,
                reason: "GitHub metadata should flow through an ASTRA-enabled host capability, not Docker workspace shell.",
                failureText: "GitHub access was requested but no GitHub host capability was available to the provider.",
                repairAction: "Enable or repair the GitHub capability."
            ))
        }
        if searchable.contains("jira") {
            controlPlaneResources.append(RuntimeControlPlaneResource(
                capability: "jira",
                source: .controlPlane,
                placement: "host_capability",
                readiness: .configured,
                reason: "Jira metadata should flow through an ASTRA-enabled host capability, not Docker workspace shell.",
                failureText: "Jira access was requested but no Jira host capability was available to the provider.",
                repairAction: "Enable or repair the Jira capability."
            ))
        }
    }

    private static func appendHostGCloudCredentialGrant(
        homeDirectoryPath: String,
        fileManager: FileManager,
        executablePath: String?,
        source: TaskLaunchResourceSource = .connector,
        missingConfigMessage: String = "Google Cloud connector is enabled, but ASTRA could not find the local gcloud config directory.",
        configGrantReason: String = "Google Cloud connector uses local gcloud authentication and may refresh tokens during CLI calls.",
        executableGrantReason: String = "Google Cloud connector uses the local gcloud CLI installation.",
        hostPathGrants: inout [RuntimePathGrant],
        credentialGrants: inout [RuntimeCredentialGrant],
        diagnostics: inout [RuntimeResourceDiagnostic]
    ) {
        let gcloudDirectory = ExecutionEnvironmentCredentialProjection
            .defaultGCPADCHostPath(homeDirectory: homeDirectoryPath)
        for supportPath in gcloudExecutableSupportPaths(
            executablePath: executablePath,
            fileManager: fileManager
        ) {
            hostPathGrants.append(RuntimePathGrant(
                path: normalizedPath(supportPath),
                access: .read,
                source: source,
                reason: executableGrantReason,
                sensitivity: .normal,
                lifetime: .run,
                exists: true
            ))
        }

        guard existingPath(gcloudDirectory, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) != nil else {
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .warning,
                code: "gcloud_config_missing",
                message: missingConfigMessage,
                repairAction: "Run `gcloud auth login` and retry the task."
            ))
            return
        }

        hostPathGrants.append(RuntimePathGrant(
            path: normalizedPath(gcloudDirectory, homeDirectoryPath: homeDirectoryPath),
            access: .readWrite,
            source: source,
            reason: configGrantReason,
            sensitivity: .cloudAuth,
            lifetime: .run,
            exists: true
        ))
        credentialGrants.append(RuntimeCredentialGrant(
            label: "Google Cloud local gcloud config",
            source: source,
            reason: "Host-side gcloud commands require access to local gcloud authentication state.",
            projectedAsEnvironment: false,
            projectedAsFile: true
        ))
    }

    private static func defaultGCloudExecutablePath(
        homeDirectoryPath: String,
        fileManager: FileManager
    ) -> String? {
        let candidates = [
            (homeDirectoryPath as NSString).appendingPathComponent("google-cloud-sdk/bin/gcloud"),
            "\(RuntimePathResolver.googleCloudSDKBin)/gcloud",
            "/usr/local/bin/gcloud",
            "/opt/homebrew/bin/gcloud",
            "/usr/bin/gcloud"
        ]
        return candidates.first { path in
            fileManager.fileExists(atPath: path)
        }
    }

    private static func gcloudExecutableSupportPaths(
        executablePath: String?,
        fileManager: FileManager
    ) -> [String] {
        guard let executablePath,
              let executable = existingPath(executablePath, fileManager: fileManager) else {
            return []
        }
        var paths = [(executable as NSString).deletingLastPathComponent]

        if let target = resolvedSymlinkTarget(for: executable, fileManager: fileManager),
           let resolvedTarget = existingPath(target, fileManager: fileManager) {
            paths.append((resolvedTarget as NSString).deletingLastPathComponent)
            if let sdkRoot = googleCloudSDKRoot(for: resolvedTarget) {
                paths.append(sdkRoot)
            }
        }
        if let sdkRoot = googleCloudSDKRoot(for: executable) {
            paths.append(sdkRoot)
        }
        return uniquePaths(paths)
    }

    private static func isGCloudExecutablePath(_ path: String) -> Bool {
        let executableName = (path as NSString).lastPathComponent.lowercased()
        return executableName == "gcloud" || executableName == "gcloud.cmd"
    }

    private static func resolvedSymlinkTarget(for path: String, fileManager: FileManager) -> String? {
        guard let target = try? fileManager.destinationOfSymbolicLink(atPath: path),
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if target.hasPrefix("/") { return target }
        let base = (path as NSString).deletingLastPathComponent
        return (base as NSString).appendingPathComponent(target)
    }

    private static func googleCloudSDKRoot(for path: String) -> String? {
        let marker = "/google-cloud-sdk/"
        guard let range = path.range(of: marker) else { return nil }
        return String(path[..<path.index(before: range.upperBound)])
    }

    private static func normalizedServiceType(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    private static func appendExistingRemoteWorkspacePathGrant(
        _ rawPath: String,
        access: TaskLaunchResourceAccess,
        reason: String,
        homeDirectoryPath: String,
        fileManager: FileManager,
        hostPathGrants: inout [RuntimePathGrant],
        diagnostics: inout [RuntimeResourceDiagnostic],
        missingCode: String
    ) {
        guard let normalized = existingPath(rawPath, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) else {
            diagnostics.append(RuntimeResourceDiagnostic(
                severity: .warning,
                code: missingCode,
                message: "ASTRA could not project remote workspace SSH path because it does not exist: \(rawPath)",
                repairAction: "Review the workspace SSH connection settings or create the missing SSH file."
            ))
            return
        }
        hostPathGrants.append(RuntimePathGrant(
            path: normalized,
            access: access,
            source: .remoteWorkspace,
            reason: reason,
            sensitivity: .credential,
            lifetime: .run,
            exists: true
        ))
    }

    private static func appendOptionalRemoteWorkspacePathGrant(
        _ rawPath: String,
        access: TaskLaunchResourceAccess,
        reason: String,
        homeDirectoryPath: String,
        fileManager: FileManager,
        hostPathGrants: inout [RuntimePathGrant]
    ) {
        guard let normalized = existingPath(rawPath, homeDirectoryPath: homeDirectoryPath, fileManager: fileManager) else {
            return
        }
        hostPathGrants.append(RuntimePathGrant(
            path: normalized,
            access: access,
            source: .remoteWorkspace,
            reason: reason,
            sensitivity: .credential,
            lifetime: .run,
            exists: true
        ))
    }

    private static func existingPath(
        _ rawPath: String,
        homeDirectoryPath: String? = nil,
        fileManager: FileManager
    ) -> String? {
        let expanded = expandPath(rawPath, homeDirectoryPath: homeDirectoryPath)
        guard expanded.hasPrefix("/") else { return nil }
        var isDirectory = ObjCBool(false)
        guard fileManager.fileExists(atPath: expanded, isDirectory: &isDirectory) else { return nil }
        return URL(fileURLWithPath: expanded, isDirectory: isDirectory.boolValue).standardizedFileURL.path
    }

    private static func normalizedPath(_ path: String, homeDirectoryPath: String? = nil) -> String {
        URL(fileURLWithPath: expandPath(path, homeDirectoryPath: homeDirectoryPath)).standardizedFileURL.path
    }

    private static func expandPath(_ path: String, homeDirectoryPath: String?) -> String {
        guard let homeDirectoryPath else {
            return (path as NSString).expandingTildeInPath
        }
        if path == "~" { return homeDirectoryPath }
        if path.hasPrefix("~/") {
            return (homeDirectoryPath as NSString)
                .appendingPathComponent(String(path.dropFirst(2)))
        }
        return (path as NSString).expandingTildeInPath
    }

    private static func uniquePaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.map { normalizedPath($0) }.filter { seen.insert($0).inserted }
    }

    private static func uniqueRawPaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.filter { path in
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            return seen.insert(trimmed).inserted
        }
    }

    private static func uniqueHostPathGrants(_ grants: [RuntimePathGrant]) -> [RuntimePathGrant] {
        var seen: Set<String> = []
        return grants.filter { grant in
            seen.insert("\(grant.source.rawValue)|\(grant.access.rawValue)|\(grant.path)").inserted
        }
    }

    private static func uniqueContainerMounts(_ grants: [RuntimeContainerMountGrant]) -> [RuntimeContainerMountGrant] {
        var seen: Set<String> = []
        return grants.filter { grant in
            seen.insert("\(grant.hostPath)|\(grant.containerPath)|\(grant.access)|\(grant.role)").inserted
        }
    }

    private static func uniqueEnvironmentGrants(_ grants: [RuntimeEnvironmentGrant]) -> [RuntimeEnvironmentGrant] {
        var seen: Set<String> = []
        return grants.filter { grant in
            seen.insert("\(grant.source.rawValue)|\(grant.key)").inserted
        }
    }

    private static func uniqueCredentialGrants(_ grants: [RuntimeCredentialGrant]) -> [RuntimeCredentialGrant] {
        var seen: Set<String> = []
        return grants.filter { grant in
            seen.insert("\(grant.source.rawValue)|\(grant.label)").inserted
        }
    }

    private static func uniqueProviderRequirements(_ grants: [RuntimeProviderRequirement]) -> [RuntimeProviderRequirement] {
        var seen: Set<String> = []
        return grants.filter { grant in
            seen.insert("\(grant.source.rawValue)|\(grant.capability)").inserted
        }
    }

    private static func uniqueControlPlaneResources(_ resources: [RuntimeControlPlaneResource]) -> [RuntimeControlPlaneResource] {
        var seen: Set<String> = []
        return resources.filter { resource in
            seen.insert("\(resource.source.rawValue)|\(resource.capability)|\(resource.placement)").inserted
        }
    }
}
