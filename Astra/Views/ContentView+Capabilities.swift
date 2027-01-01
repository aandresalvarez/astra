import SwiftUI
import ASTRAModels

/// "All capabilities" and the pages behind it, in a window with workspace
/// navigation.
extension ContentView {
    var isAllCapabilitiesOpen: Bool { openGlobalPage == .allCapabilities }
    var capabilityDirectory: CapabilityDirectory { runtime.capabilityDirectory }
    var shellCapabilityAttention: CapabilityAttentionModel? { usesWorkspaceShell ? runtime.capabilityAttention : nil }

    /// Today's window can change what these pages show.
    func capabilityEditorClosed() {
        if usesWorkspaceShell { CapabilityPageActions.editorClosed(modelContext: modelContext) }
    }

    /// No task and no workspace is open here, so the row has none of the
    /// buttons that need one.
    var allCapabilitiesColumn: some View {
        let inUse = workspaces.filter(\.isInUse)
        let home = effectiveWorkspace.flatMap { $0.isInUse ? $0 : nil } ?? inUse.first
        return WorkspaceShellDetail(
            header: AllCapabilitiesHeader(
                state: capabilityPages, directory: capabilityDirectory, canAdd: home != nil,
                onBack: openWorkspaceCapabilities
            ),
            trailing: EmptyView()
        ) {
            VStack(spacing: 0) {
                topNoticeBanners
                AllCapabilitiesPages(
                    state: capabilityPages,
                    actions: .live(
                        state: capabilityPages, directory: capabilityDirectory,
                        attention: runtime.capabilityAttention, modelContext: modelContext,
                        workspaces: inUse.map(CapabilityWorkspaceRef.init), currentWorkspace: home?.id,
                        workspace: workspaceInUse, openWorkspace: openWorkspaceCapabilities
                    )
                )
                .equatable()
            }
        }
        .modifier(AllCapabilitiesAdding(
            state: capabilityPages,
            workspace: capabilityPages.origin.flatMap { workspaceInUse($0.id) } ?? home,
            findWorkspace: liveWorkspace,
            installed: { capabilityDirectory.entries.filter(\.isInstalled).map(\.package) }
        ))
        .onChange(of: workspaces.filter(\.isLive).map(\.name)) { capabilityPages.refreshOrigin { liveWorkspace($0)?.name } }
        // For the Window menu, where the bar gives the name of the workspace.
        .navigationTitle(AllCapabilitiesCrumb.rootTitle)
    }

    private func liveWorkspace(_ id: UUID) -> Workspace? {
        workspaces.first { $0.isLive && $0.id == id }
    }

    private func workspaceInUse(_ id: UUID) -> Workspace? {
        liveWorkspace(id).flatMap { $0.isInUse ? $0 : nil }
    }

    // MARK: - Ways in and out

    /// From the bar there is no way back to offer: every workspace is in the bar.
    func openAllCapabilities() { openCapabilities(.list) }

    private func openCapabilities(_ route: CapabilityRoute, from workspace: Workspace? = nil) {
        capabilityPages.open(route, from: workspace.map { .init(id: $0.id, name: $0.name) })
        navigateWorkspace { sceneSelection.openAllCapabilities() }
    }

    /// The Capabilities page of a workspace, with one row open.
    private func openWorkspaceCapabilities(_ id: UUID, opened: String?) {
        guard let workspace = liveWorkspace(id) else { return }
        // It was on the page that closes now. What fails while it closes comes
        // after this, and shows there.
        capabilityPages.failure = nil
        openWorkspaceSection(.capabilities, in: workspace)
        capabilityPages.openRow(opened, at: sceneSelection.sectionRequest)
    }

    /// For the notice of a task that waits for a capability.
    var openCapabilitiesPage: (() -> Void)? {
        guard usesWorkspaceShell else { return nil }
        return { effectiveWorkspace.map { openWorkspaceSection(.capabilities, in: $0) } }
    }

    var openedCapability: String? { capabilityPages.openedRow(at: sceneSelection.sectionRequest) }

    var workspaceCapabilityRoutes: WorkspaceCapabilityRoutes {
        WorkspaceCapabilityRoutes(
            openAll: { openCapabilities(.list, from: $0) },
            openCapability: { openCapabilities(.capability($0), from: $1) },
            openConnection: { openCapabilities(.connection($0, of: $1), from: $2) },
            addConnection: { openCapabilities(.newConnection(of: $0), from: $1) },
            editOwn: openConfigureTab,
            manage: openCapabilitiesManager,
            failure: capabilityPages.lateFailure,
            dismissFailure: { capabilityPages.failure = nil }
        )
    }

    /// The list is read from the disk, so not before somebody can see it.
    var showsCapabilities: Bool {
        usesWorkspaceShell && (isAllCapabilitiesOpen || sceneSelection.workspaceSection == .capabilities)
    }
}
