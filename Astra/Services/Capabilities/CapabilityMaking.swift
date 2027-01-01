import Foundation
import SwiftData
import ASTRACore
import ASTRAModels

/// Adds or changes the capability of a form.
@MainActor
struct CapabilityMaking {
    let modelContext: ModelContext
    var service = CapabilityCatalogActionService()
    /// Only a test reads a staged version in another way.
    var reviewStaged: ((_ id: String) throws -> PluginStagedReview)?

    /// It is in the list, and off in every workspace. `workspace` is only where
    /// the person was.
    func add(_ package: PluginPackage, from workspace: Workspace) async throws -> String {
        try add(package, from: workspace, knowing: await facts())
    }

    private func add(_ package: PluginPackage, from workspace: Workspace, knowing facts: Facts) throws -> String {
        guard workspace.isLive else { throw CapabilityMakingError.workspaceGone }
        // Another window can have added it since the form looked.
        guard !facts.installed.contains(where: { $0.id.lowercased() == package.id.lowercased() }) else {
            throw CapabilityFormError.nameTaken(package.name)
        }
        try refuseLeftovers(of: package)
        do {
            return try service.create(
                package, enableHere: false, sourceURL: nil, workspace: workspace, modelContext: modelContext,
                policyContext: PluginCatalogApprovalState.policyContext(
                    workspace: workspace, approvalRecords: facts.approvals
                ),
                traceID: AuditTrace.make("capability-create")
            ).package.id
        } catch CapabilityPackageCreationError.invalidPackage(let report) {
            throw CapabilityMakingError.notUsable(report.blockers.first?.message ?? report.summary)
        }
    }

    /// It changes in every workspace that uses it.
    ///
    /// Over a version that a workspace has on, an import only waits for a
    /// review. Here the person wrote the new version and pressed Save, so that
    /// is the review: it is approved at once, which moves the library, the
    /// approval and every workspace in one step, or none of them.
    func change(_ package: PluginPackage, from workspace: Workspace) async throws {
        try change(package, from: workspace, knowing: await facts())
    }

    private func change(_ package: PluginPackage, from workspace: Workspace, knowing facts: Facts) throws {
        guard let installed = facts.installed.first(where: { $0.id == package.id }) else {
            throw CapabilityMakingError.capabilityGone(package.name)
        }
        guard !facts.isFromSource(installed) else { throw CapabilityMakingError.fromSource(installed.name) }
        guard CapabilityForm.canEdit(installed) else { throw CapabilityFormError.notEditable(installed.name) }
        guard Self.isNewer(package, than: installed) else { throw CapabilityMakingError.changedMeanwhile(installed.name) }
        guard service.library.stagedPackage(id: package.id) == nil else {
            throw CapabilityMakingError.waitsForReview(installed.name)
        }

        let report = CapabilityPackageValidator.validate(
            source: Self.source(of: package, over: installed), installedPackages: facts.installed, checkPrerequisites: false
        )
        guard report.canInstall else {
            throw CapabilityMakingError.notUsable(report.blockers.first?.message ?? report.summary)
        }
        guard workspace.isLive else { throw CapabilityMakingError.workspaceGone }
        if case .refusedByWorkspace(let name, let reason)? = PluginUpdateService.refusals(
            for: package, modelContext: modelContext, approvalRecords: facts.approvals
        ).first { throw CapabilityMakingError.refused(workspace: name, reason: reason) }
        do {
            // A task that runs leaves edits of its own unsaved all the time.
            // They neither stop this change nor are saved or lost with it.
            try PluginAddContext.perform(workspace: workspace, context: modelContext) { workspace, context in
                // Another window can have saved while the facts were read. From
                // here to the end nobody comes between.
                guard service.library.installedPackage(id: package.id) == installed else {
                    throw CapabilityMakingError.changedMeanwhile(installed.name)
                }
                let result = try service.importPlugin(
                    report, workspace: workspace, modelContext: context, traceID: AuditTrace.make("capability-change")
                )
                if result.staged { try approve(package, over: installed, in: context) }
            }
        } catch PluginOperations.OperationError.pendingEdits {
            throw CapabilityMakingError.unsavedEdits
        } catch PluginUpdateService.UpdateError.refusedByWorkspace(let name, let reason) {
            throw CapabilityMakingError.refused(workspace: name, reason: reason)
        }
    }

    /// Adds or changes the capability of `form` before it returns, and gives its
    /// ID. Only for the question before the app quits or a window closes, which
    /// cannot wait for another thread: the files are read here.
    func saveAtOnce(_ form: CapabilityForm, from workspace: Workspace) throws -> String {
        let installed = CapabilityRuntimeResourceMatcher.packageDefinitions(library: service.library)
        if form.isOutdated(by: installed), let name = form.editing?.name {
            throw CapabilityMakingError.changedMeanwhile(name)
        }
        let package = try form.package(installed: installed)
        let facts = Self.readFacts(library: service.library, sources: service.sourceStore)
        guard form.editing != nil else { return try add(package, from: workspace, knowing: facts) }
        try change(package, from: workspace, knowing: facts)
        return package.id
    }

    private func approve(_ package: PluginPackage, over installed: PluginPackage, in modelContext: ModelContext) throws {
        // Nothing of a change that failed may wait for somebody to find it: it
        // would stop every later one. Nothing waited before, so what waits now
        // is from here.
        let review: PluginStagedReview
        do {
            review = try reviewStaged?(package.id) ?? service.reviewStaged(id: package.id)
        } catch {
            // Without a review the usual way to discard it is closed too. No
            // approval has begun, so its files are all that there is of it.
            try? service.sourceStore.exclusively(pluginID: package.id) {
                try service.library.removeStaged(id: package.id)
            }
            throw error
        }
        do {
            try service.approveStaged(review, modelContext: modelContext, approvedBy: "user")
        } catch {
            // One that was saved all the same goes on by itself.
            if !CapabilityCatalogActionService.mayBeSaved(error),
               service.library.installedPackage(id: package.id)?.version == installed.version,
               let left = try? service.reviewStaged(id: package.id), left.digest == review.digest {
                try? service.discardStaged(left, modelContext: modelContext)
            }
            throw error
        }
    }

    // MARK: - What is there already

    private struct Facts: Sendable {
        let installed: [PluginPackage]
        let approvals: [CapabilityApprovalRecord]
        /// Those that a source installed, and that still are its copy.
        let fromSource: Set<String>

        func isFromSource(_ package: PluginPackage) -> Bool { fromSource.contains(package.id) }
    }

    /// From files, so not on the main actor.
    private func facts() async -> Facts {
        let library = service.library
        let sources = service.sourceStore
        return await Task.detached(priority: .userInitiated) {
            Self.readFacts(library: library, sources: sources)
        }.value
    }

    private nonisolated static func readFacts(library: CapabilityLibrary, sources: PluginSourceStore) -> Facts {
        let installed = library.installedPackages()
        let provenance = sources.provenance()
        let known = (try? sources.sources()) ?? []
        let fromSource = installed.filter { package in
            provenance[package.id] != nil
                && known.contains { PluginSourceCatalog.isOwnCopy(package, of: $0, provenance: provenance) }
        }
        return Facts(
            installed: installed, approvals: CapabilityApprovalStore().records(), fromSource: Set(fromSource.map(\.id))
        )
    }

    /// A workspace can still have on what this Mac has no file of any more, and
    /// an account can outlive the capability it was made for. A new one with
    /// that ID would be on there at once, and get its key.
    private func refuseLeftovers(of package: PluginPackage) throws {
        let id = package.id
        let activations = try modelContext.fetchCount(
            FetchDescriptor<PluginActivation>(predicate: #Predicate { $0.pluginID == id })
        )
        let accounts = try modelContext.fetchCount(
            FetchDescriptor<Connector>(predicate: #Predicate { $0.originPackageID == id })
        )
        guard activations == 0, accounts == 0 else { throw CapabilityMakingError.leftovers(package.name) }
    }

    private static func isNewer(_ package: PluginPackage, than installed: PluginPackage) -> Bool {
        guard let new = SemanticVersion(string: package.version), let old = SemanticVersion(string: installed.version) else {
            return false
        }
        return new > old
    }

    /// With the picture that the installed copy has, when it has one.
    private static func source(of package: PluginPackage, over installed: PluginPackage) -> CapabilityPackageSource {
        let manifest = package.iconDescriptor.kind == .asset ? installed.sourceMetadata?.url : nil
        return CapabilityPackageSource(
            package: package, manifestURL: manifest, assetRootURL: manifest?.deletingLastPathComponent()
        )
    }
}

enum CapabilityMakingError: LocalizedError, Equatable {
    case workspaceGone
    case capabilityGone(String)
    case fromSource(String)
    case changedMeanwhile(String)
    case waitsForReview(String)
    case leftovers(String)
    case refused(workspace: String, reason: String)
    case unsavedEdits
    case notUsable(String)

    var errorDescription: String? {
        switch self {
        case .workspaceGone: "This workspace is not there any more. Nothing was saved."
        case .capabilityGone(let name): "\(name) is not on this Mac any more. Nothing was saved."
        case .fromSource(let name): "\(name) comes from a source, so it is changed there."
        case .changedMeanwhile(let name): "\(name) was changed in the meantime. Open it again, and make your change there."
        case .waitsForReview(let name): "Another version of \(name) waits for your review. Approve it or discard it first."
        case .leftovers(let name): "A workspace still has something of an earlier \(name). Choose another name."
        case .refused(let workspace, let reason): "\(workspace) cannot take this change: \(reason) Nothing was changed."
        case .unsavedEdits: "Another edit of a capability is not saved yet. Save it, and try again."
        case .notUsable(let reason): "This cannot be saved. \(reason)"
        }
    }
}
