import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels

/// The capabilities of the selected workspace: loaded once for the header, and
/// read by Overview and the Capabilities page. All of them read one value, so
/// the number on the tab changes in the same moment as a switch on the page.
@MainActor
@Observable
final class WorkspaceShellCapabilityRows {
    private struct Loaded: Equatable {
        let workspaceID: UUID
        let activation: WorkspaceCapabilityActivationState
        let facts: WorkspaceCapabilityFacts
        let rows: [WorkspaceHomeCapabilityRow]
    }

    private var loaded: Loaded?
    /// The library as it was read last, with the policy of one workspace.
    @ObservationIgnored private var catalog: (workspaceID: UUID, snapshot: ApprovedCapabilitiesSnapshot)?

    /// What is on in a workspace, nil while it loads.
    subscript(workspace: Workspace) -> [WorkspaceHomeCapabilityRow]? {
        get { current(for: workspace)?.rows }
        set { show(newValue.map(WorkspaceCapabilityFacts.init(listing:)), for: workspace) }
    }

    /// Everything the workspace has, on or off. Nil while it loads.
    func facts(of workspace: Workspace) -> WorkspaceCapabilityFacts? { current(for: workspace)?.facts }

    func show(_ facts: WorkspaceCapabilityFacts?, for workspace: Workspace) {
        let new = workspace.isLive ? facts.map {
            Loaded(
                workspaceID: workspace.id, activation: WorkspaceCapabilityActivation.state(of: workspace),
                facts: $0, rows: $0.homeRows
            )
        } : nil
        if new != loaded { loaded = new }
    }

    /// Whether the rows are the ones of `workspace` and nothing was turned on or
    /// off in it since.
    func isCurrent(for workspace: Workspace) -> Bool {
        current(for: workspace)?.activation == WorkspaceCapabilityActivation.state(of: workspace)
    }

    // MARK: From the store

    /// Builds the rows again from what the store has and the library that was
    /// read last. After a change on the page this runs in the same turn.
    func rebuild(
        for workspace: Workspace, skills: [Skill], connectors: [Connector], tools: [LocalTool]
    ) {
        guard workspace.isLive, let catalog, catalog.workspaceID == workspace.id else { return }
        let facts = PerformanceTelemetry.measure("workspace_capability_facts", thresholdMilliseconds: 20) {
            WorkspaceCapabilityFacts(
                workspace: workspace, globalSkills: skills, globalConnectors: connectors, globalTools: tools,
                catalog: catalog.snapshot
            )
        }
        show(facts, for: workspace)
    }

    /// The same, for a caller without the shared rows. It fetches them, so it is
    /// for an action and never for a body.
    func rebuild(for workspace: Workspace) {
        guard workspace.isLive, let context = workspace.modelContext else { return }
        do {
            rebuild(
                for: workspace,
                skills: try context.fetch(FetchDescriptor<Skill>(predicate: #Predicate { $0.isGlobal == true })),
                connectors: try context.fetch(FetchDescriptor<Connector>(predicate: #Predicate { $0.isGlobal == true })),
                tools: try context.fetch(FetchDescriptor<LocalTool>(predicate: #Predicate { $0.isGlobal == true }))
            )
        } catch {
            // The rows stay as they were; the loader sees the change as well.
            AppLogger.error("Could not read the shared capabilities: \(error.localizedDescription)", category: "UI")
        }
    }

    func keep(_ snapshot: ApprovedCapabilitiesSnapshot, for workspaceID: UUID) {
        catalog = (workspaceID, snapshot)
    }

    // MARK: Typed and not saved

    /// Projects that could not be saved when their field left the screen.
    struct UnsavedProjects: Equatable {
        let text: String
        let reason: String
    }

    /// By workspace and connection. The page is gone by then, so its state
    /// cannot keep them. They stay until they are saved or discarded.
    private var unsaved: [UUID: [UUID: UnsavedProjects]] = [:]

    func unsavedProjects(of connection: UUID, in workspaceID: UUID) -> UnsavedProjects? {
        unsaved[workspaceID]?[connection]
    }

    func keepUnsaved(_ projects: UnsavedProjects?, of connection: UUID, in workspaceID: UUID) {
        guard unsaved[workspaceID]?[connection] != projects else { return }
        unsaved[workspaceID, default: [:]][connection] = projects
    }

    // MARK: The library

    /// The package behind a row, as the library has it.
    func package(_ id: String) -> PluginPackage? {
        (catalog?.snapshot.packages ?? []).first { $0.id == id }
            ?? PluginCatalog.builtInPackages.first { $0.id == id }
    }

    private func current(for workspace: Workspace) -> Loaded? {
        guard workspace.isLive, let loaded, loaded.workspaceID == workspace.id else { return nil }
        return loaded
    }
}

/// Fills `WorkspaceShellCapabilityRows`. It is a view of its own, compared by
/// what it loads: a view with queries is never equal to its copy, so as a
/// modifier of the row it would run at each pass of the header.
struct WorkspaceShellCapabilityLoader: View, Equatable {
    let workspace: Workspace
    let rows: WorkspaceShellCapabilityRows

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.rows === rhs.rows
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .modifier(WorkspaceCapabilityFactsLoader(workspace: workspace, rows: rows))
    }
}

/// Reads the library off the main actor and builds the rows when something they
/// come from changes, so no `body` scans the Capabilities or approvals folders.
struct WorkspaceCapabilityFactsLoader: ViewModifier {
    let workspace: Workspace
    let rows: WorkspaceShellCapabilityRows
    /// Reads the catalog for the packs of a workspace, off the main actor.
    var readCatalog: @Sendable ([String]) -> ApprovedCapabilitiesSnapshot = Self.readInstalledCatalog
    /// Where the library and the approvals say that they changed.
    var notifications: NotificationCenter = .default

    @Query(filter: #Predicate<Skill> { $0.isGlobal == true })
    private var globalSkills: [Skill]
    @Query(filter: #Predicate<Connector> { $0.isGlobal == true })
    private var globalConnectors: [Connector]
    @Query(filter: #Predicate<LocalTool> { $0.isGlobal == true })
    private var globalTools: [LocalTool]
    @State private var catalog: LoadedCatalog?
    @State private var catalogReloads = 0
    @State private var lastBuild = LastBuild()

    private struct LoadedCatalog {
        let workspaceID: UUID
        let snapshot: ApprovedCapabilitiesSnapshot
    }

    /// What the rows were built from. A class: writing it must not run `body`.
    private final class LastBuild {
        var signature: CapabilityRailSnapshotSignature?
    }

    private struct LoadKey: Hashable {
        let workspaceID: UUID
        let packIDs: [String]
        let reload: Int
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: loadKey?.workspaceID) {
                // Show the loading state, not the previous workspace's rows.
                rows.show(nil, for: workspace)
            }
            .task(id: loadKey) {
                guard let key = loadKey else { return }
                await load(key)
            }
            .task(id: signature) { rebuild() }
            .onReceive(notifications.publisher(for: .capabilityApprovalsChanged)) { _ in
                DispatchQueue.main.async { catalogReloads += 1 }
            }
            // A package added, removed or updated in the library without an
            // approval write.
            .onReceive(notifications.publisher(for: .capabilityPackagesChanged)) { _ in
                DispatchQueue.main.async { catalogReloads += 1 }
            }
    }

    /// Nil for a deleted workspace: this body can run once more before its
    /// owner leaves the screen.
    private var loadKey: LoadKey? {
        guard workspace.isLive else { return nil }
        return LoadKey(
            workspaceID: workspace.id,
            packIDs: WorkspaceCapabilityActivation.state(of: workspace).packIDs,
            reload: catalogReloads
        )
    }

    private var signature: CapabilityRailSnapshotSignature? {
        guard workspace.isLive, let catalog, catalog.workspaceID == workspace.id else { return nil }
        return CapabilityRailSnapshotSignature(
            workspace: workspace,
            globalSkills: globalSkills, globalConnectors: globalConnectors, globalTools: globalTools,
            packages: catalog.snapshot.packages, approvalRecords: catalog.snapshot.records,
            packPolicy: catalog.snapshot.packPolicy
        )
    }

    private func rebuild() {
        guard let signature,
              rows.facts(of: workspace) == nil || signature != lastBuild.signature else { return }
        lastBuild.signature = signature
        rows.rebuild(for: workspace, skills: globalSkills, connectors: globalConnectors, tools: globalTools)
    }

    @Sendable
    private nonisolated static func readInstalledCatalog(packIDs: [String]) -> ApprovedCapabilitiesSnapshot {
        ApprovedCapabilitiesSnapshot(
            packages: CapabilityLibrary().installedPackages(),
            records: CapabilityApprovalStore().records(),
            packPolicy: PackWorkspacePolicyProvider.resolvedPolicy(enabledPackIDs: packIDs)
        )
    }

    private func load(_ key: LoadKey) async {
        let read = readCatalog
        let snapshot = await Task.detached(priority: .userInitiated) { read(key.packIDs) }.value
        guard !Task.isCancelled else { return }
        rows.keep(snapshot, for: key.workspaceID)
        catalog = LoadedCatalog(workspaceID: key.workspaceID, snapshot: snapshot)
        // Not left to `.task(id: signature)`: SwiftUI drops a change of an id
        // that already changed twice in the same frame, and the rows would stay
        // empty for good.
        rebuild()
    }
}

/// What the library and the approvals said when they were last read.
struct ApprovedCapabilitiesSnapshot: Sendable {
    var packages: [PluginPackage]
    var records: [CapabilityApprovalRecord]
    var packPolicy: PackResolvedPolicy
}
