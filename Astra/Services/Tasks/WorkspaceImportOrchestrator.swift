import Foundation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

struct WorkspaceCreationResult {
    let workspace: Workspace
    /// One line per selected capability that could not be added, naming it
    /// and the installer's own reason. The workspace is usable without them.
    let capabilityEnableFailures: [String]

    var hasCapabilityEnableFailures: Bool { !capabilityEnableFailures.isEmpty }
}

/// What a setup surface does next: close and report, or keep its draft.
enum WorkspaceCreationOutcome: Equatable {
    case notCreated
    case created
    /// The workspace was created, but these quick-start capabilities were
    /// not added — surfaced so setup doesn't silently report success.
    case createdWithCapabilityIssues([String])
    /// Nothing was created: the selected capabilities need accounts, and the
    /// account credential journal refuses this store until the person
    /// recovers it. Asked first, so the typed setup survives the recovery.
    case needsCredentialRecovery

    var didCreate: Bool {
        switch self {
        case .created, .createdWithCapabilityIssues: return true
        case .notCreated, .needsCredentialRecovery: return false
        }
    }
}

struct WorkspaceCreationAttempt {
    let workspace: Workspace?
    let outcome: WorkspaceCreationOutcome
}

struct WorkspaceImportResult {
    let imported: [Workspace]

    var selectedWorkspace: Workspace? {
        imported.last
    }
}

@MainActor
struct ContentWorkspaceActionCoordinator {
    let modelContext: ModelContext
    let taskQueue: TaskQueue
    let workspacesRoot: String

    var resolvedRoot: String {
        if !workspacesRoot.isEmpty { return workspacesRoot }
        return AppChannel.current.defaultWorkspacesRoot
    }

    /// Creation behind its one admission check. Every other reason a
    /// capability can't be added is reported after the workspace exists.
    func attemptWorkspaceCreation(from draft: NewWorkspaceDraft, source: String) -> WorkspaceCreationAttempt {
        guard draft.canCreate else { return WorkspaceCreationAttempt(workspace: nil, outcome: .notCreated) }
        if selectedPackages(in: draft).contains(where: { !$0.connectors.isEmpty }),
           CapabilityCatalogActionService().credentialEditingNeedsRecovery(modelContext: modelContext) {
            AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: [
                // Short on purpose: the logger redacts long token-shaped values.
                "source": source, "result": "needs_credential_recovery"
            ], level: .warning)
            return WorkspaceCreationAttempt(workspace: nil, outcome: .needsCredentialRecovery)
        }
        guard let result = createWorkspace(from: draft, source: source) else {
            return WorkspaceCreationAttempt(workspace: nil, outcome: .notCreated)
        }
        let failures = result.capabilityEnableFailures
        return WorkspaceCreationAttempt(workspace: result.workspace,
            outcome: failures.isEmpty ? .created : .createdWithCapabilityIssues(failures))
    }

    func createWorkspace(from draft: NewWorkspaceDraft, source: String) -> WorkspaceCreationResult? {
        guard draft.canCreate else { return nil }

        let coordinator = TaskLifecycleCoordinator(modelContext: modelContext, taskQueue: taskQueue)
        let workspace = coordinator.createWorkspace(name: draft.trimmedName, rootPath: resolvedRoot)
        workspace.instructions = draft.trimmedInstructions
        draft.tile.apply(to: workspace)
        // Checkpoint the instructions before applying capabilities: a failed
        // capability enable calls modelContext.rollback(), which reverts
        // every uncommitted change in the context back to the last save —
        // without this save, that would also discard the instructions set
        // above since they were never committed. Auto-exports rather than
        // using saveWithoutAutoExport: unlike that helper's documented
        // "superseded by a later save-and-export" contract, there is no
        // guaranteed later export here — no capabilities may be selected,
        // or every selected one may fail, in which case this is the only
        // save that ever runs, and the workspace's JSON mirror must not be
        // left with the pre-instructions snapshot TaskLifecycleCoordinator
        // .createWorkspace already exported.
        WorkspacePersistenceCoordinator.saveAndAutoExport(
            workspace: workspace,
            modelContext: modelContext,
            auditFields: ["operation": "save_workspace_instructions"]
        )
        let failures = applyNewWorkspaceCapabilities(to: workspace, from: draft, source: source)
        return WorkspaceCreationResult(workspace: workspace, capabilityEnableFailures: failures)
    }

    func importWorkspaces(
        from urls: [URL],
        existingWorkspaces: [Workspace],
        askDuplicateAction: (String, Int) -> TaskLifecycleCoordinator.DuplicateAction
    ) -> WorkspaceImportResult {
        WorkspaceImportOrchestrator(modelContext: modelContext, taskQueue: taskQueue)
            .importWorkspaces(
                from: urls,
                existingWorkspaces: existingWorkspaces,
                askDuplicateAction: askDuplicateAction
            )
    }

    /// The quick-start capabilities the draft selected, in the setup's order.
    private func selectedPackages(in draft: NewWorkspaceDraft) -> [PluginPackage] {
        let selectedIDs = draft.selectedCapabilityIDs
        guard !selectedIDs.isEmpty else { return [] }

        var packagesByID: [String: PluginPackage] = [:]
        for package in PluginCatalog.builtInPackages {
            packagesByID[package.id] = package
        }
        return OnboardingCapabilitySetup.configurableOptions.compactMap { option -> PluginPackage? in
            guard let packageID = option.packageID, selectedIDs.contains(packageID) else { return nil }
            return packagesByID[packageID]
        }
    }

    /// Returns one line per selected capability that failed to enable, with
    /// the installer's own reason, so the caller reports what happened
    /// instead of unqualified success or a guessed cause — see
    /// `WorkspaceCreationResult.capabilityEnableFailures`.
    @discardableResult
    private func applyNewWorkspaceCapabilities(to workspace: Workspace, from draft: NewWorkspaceDraft, source: String) -> [String] {
        let packages = selectedPackages(in: draft)
        guard !packages.isEmpty else { return [] }

        let installer = CapabilityInstaller()
        let policyContext = CapabilityCatalogPolicyContext.currentUser(
            workspace: workspace,
            approvalRecords: CapabilityApprovalStore().records()
        )
        var failures: [String] = []
        var enabledAnyCapability = false
        for package in packages {
            let inputs = draft.capabilityConfiguration.installationInputs(for: package.id)
            let traceID = AuditTrace.make("workspace-capability")
            AppLogger.breadcrumb(action: "onboarding_capability_enable_selected", category: "Capabilities", traceID: traceID, fields: [
                "source": source,
                "package_id": package.id,
                "package_name": package.name,
                "workspace_id": workspace.id.uuidString,
                "credential_input_count": String(inputs.credentialInputs.count),
                "config_input_count": String(inputs.configInputs.count),
                "base_url_override_count": String(inputs.baseURLOverrides.count)
            ])
            do {
                try installer.install(
                    package,
                    into: workspace,
                    modelContext: modelContext,
                    credentialInputs: inputs.credentialInputs,
                    configInputs: inputs.configInputs,
                    baseURLOverrides: inputs.baseURLOverrides,
                    allowCredentialUserInteraction: inputs.credentialInputs.values.contains { !$0.isEmpty },
                    policyContext: policyContext,
                    traceID: traceID
                )
                enabledAnyCapability = true
            } catch {
                failures.append("\(package.name): \(error.localizedDescription)")
                AppLogger.audit(.capabilityEnableFailed, category: "Capabilities", fields: [
                    "source": source,
                    "trace_id": traceID,
                    "package_id": package.id,
                    "package_name": package.name,
                    "package_version": package.version,
                    "workspace_id": workspace.id.uuidString,
                    "error_type": String(describing: type(of: error))
                ], level: .error)
            }
        }
        if enabledAnyCapability {
            // Each installer call owns its global library mutation event. The
            // workspace projection changed as one onboarding action, so emit a
            // single scoped invalidation after the batch completes.
            CapabilityCatalogPersistenceEvents.post(.workspace(workspace.id))
        }
        return failures
    }
}

@MainActor
struct WorkspaceImportOrchestrator {
    let modelContext: ModelContext
    let taskQueue: TaskQueue

    /// `sharedAccountIDs`: the file account IDs the person confirmed may be
    /// one row across the workspaces imported together. Each file is its own
    /// trust domain, so without a confirmation (the import has no review
    /// step yet) every workspace gets its own row
    /// (`WorkspaceConfigManager.ImportSession`).
    func importWorkspaces(
        from urls: [URL],
        existingWorkspaces: [Workspace],
        sharedAccountIDs: Set<String> = [],
        askDuplicateAction: (String, Int) -> TaskLifecycleCoordinator.DuplicateAction
    ) -> WorkspaceImportResult {
        let coordinator = TaskLifecycleCoordinator(modelContext: modelContext, taskQueue: taskQueue)
        var imported: [Workspace] = []
        var knownWorkspaces = existingWorkspaces
        // One for the whole action: the child workspaces of a parent
        // `Workspaces` folder share only the accounts the person confirmed.
        let importSession = WorkspaceConfigManager.ImportSession(sharedAccountIDs: sharedAccountIDs)

        for candidate in WorkspaceImportDiscovery.candidates(for: urls) {
            let workspace: Workspace?
            if let configURL = candidate.configURL {
                workspace = coordinator.importFromConfig(
                    at: configURL,
                    existingWorkspaces: knownWorkspaces,
                    importSession: importSession,
                    askDuplicateAction: askDuplicateAction
                )
            } else {
                workspace = coordinator.createWorkspaceFromFolder(
                    candidate.folderURL,
                    existingWorkspaces: knownWorkspaces,
                    askDuplicateAction: askDuplicateAction
                )
            }

            if let workspace {
                imported.append(workspace)
                knownWorkspaces.append(workspace)
            }
        }

        for workspace in imported {
            coordinator.importSessionsIfNeeded(for: workspace)
        }

        WorkspacePersistenceCoordinator.saveWithoutAutoExport(
            modelContext: modelContext,
            auditFields: ["operation": "save_imported_workspaces"]
        )
        // One that replaced a workspace has its ID and its name, so a window
        // does not see that its connections are other ones now.
        if !imported.isEmpty { CapabilityCatalogPersistenceEvents.post(.global) }

        for workspace in imported {
            CodexSessionUsageCorrectionService.correct(workspace: workspace, modelContext: modelContext)
            WorkspaceConfigManager.autoExport(workspace: workspace, modelContext: modelContext)
        }

        if !imported.isEmpty {
            AppLogger.audit(.workspaceImported, category: "App", fields: [
                "workspace_count": String(imported.count)
            ])
        }

        return WorkspaceImportResult(imported: imported)
    }
}
