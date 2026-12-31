import SwiftData
import SwiftUI
import ASTRAModels

/// The Apps page with the apps of its workspace.
struct WorkspaceAppsQueryPage: View {
    let workspace: Workspace
    let onNewApp: () -> Void
    let onOpen: ((WorkspaceApp) -> Void)?

    @Query private var apps: [WorkspaceApp]
    @State private var isImporting = false
    @State private var isBrowsingLibrary = false

    init(workspace: Workspace, onNewApp: @escaping () -> Void, onOpen: ((WorkspaceApp) -> Void)?) {
        self.workspace = workspace
        self.onNewApp = onNewApp
        self.onOpen = onOpen
        let workspaceID = workspace.id
        _apps = Query(
            filter: #Predicate<WorkspaceApp> { app in
                app.workspaceID == workspaceID
            },
            sort: \WorkspaceApp.name
        )
    }

    var body: some View {
        WorkspaceAppsPage(
            apps: apps,
            onNewApp: onNewApp,
            onImport: { isImporting = true },
            onBrowseLibrary: { isBrowsingLibrary = true },
            onOpen: { onOpen?($0) }
        )
        .modifier(WorkspaceAppInstallSheets(
            workspace: workspace,
            isImporting: $isImporting,
            isBrowsingLibrary: $isBrowsingLibrary,
            onInstalled: onOpen
        ))
    }
}

struct WorkspaceAppsPage: View {
    let apps: [WorkspaceApp]
    let onNewApp: () -> Void
    let onImport: () -> Void
    let onBrowseLibrary: () -> Void
    let onOpen: (WorkspaceApp) -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        let copy = WorkspaceSectionPageCopy.apps

        WorkspacePage {
            WorkspacePageHeader(
                title: copy.title, detail: copy.detail(isEmpty: apps.isEmpty, isArchived: isArchived)
            ) {
                if !isArchived { addMenu(copy.addTitle) }
            }
            if !apps.isEmpty {
                WorkspacePageCard {
                    ForEach(apps) { app in
                        WorkspaceSectionRow(
                            isFirst: app.id == apps.first?.id,
                            symbolName: app.icon.isEmpty ? WorkspaceSection.apps.symbolName : app.icon,
                            title: app.name,
                            detail: app.appDescription.trimmingCharacters(in: .whitespacesAndNewlines),
                            onOpen: Self.opens(app, isArchived: isArchived) ? { onOpen(app) } : nil
                        )
                    }
                }
            }
        }
    }

    /// A draft opens in the Studio, which only builds.
    static func opens(_ app: WorkspaceApp, isArchived: Bool) -> Bool {
        !isArchived || app.lifecycleStatus != .draft
    }

    /// One button for every way to get an app: a click builds one, its arrow
    /// offers the two that bring in a finished one.
    private func addMenu(_ title: String) -> some View {
        Menu {
            Button("Import app…", action: onImport)
            Button("Browse library…", action: onBrowseLibrary)
        } label: {
            Label(title, systemImage: "plus")
        } primaryAction: {
            onNewApp()
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.large)
        .fixedSize()
        .help("Build an app, or open the menu to import one")
    }
}
