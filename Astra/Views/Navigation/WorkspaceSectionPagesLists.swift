import SwiftData
import SwiftUI
import ASTRAModels

/// The Apps page with the apps of its workspace.
struct WorkspaceAppsQueryPage: View {
    let workspace: Workspace
    let onNewApp: () -> Void
    let onOpen: (WorkspaceApp) -> Void

    @Query private var apps: [WorkspaceApp]
    @State private var isImporting = false
    @State private var isBrowsingLibrary = false

    init(workspace: Workspace, onNewApp: @escaping () -> Void, onOpen: @escaping (WorkspaceApp) -> Void) {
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
            onOpen: onOpen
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
        let apps = apps.filter(\.isLive)

        WorkspacePage {
            WorkspacePageHeader(
                title: copy.title, detail: copy.detail(isEmpty: apps.isEmpty, isArchived: isArchived)
            ) {
                if !isArchived { addMenu(copy.addTitle) }
            }
            if !apps.isEmpty {
                WorkspacePageCard {
                    ForEach(apps) { app in
                        // The list asks for a row again by itself.
                        if app.isLive {
                            WorkspaceSectionRow(
                                isFirst: app === apps.first,
                                symbolName: app.icon.isEmpty ? WorkspaceSection.apps.symbolName : app.icon,
                                title: app.name,
                                detail: WorkspaceAppRowText.detail(of: app),
                                onOpen: Self.opens(app, isArchived: isArchived) ? { onOpen(app) } : nil
                            )
                        }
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

/// The line under the name of an app: what keeps it from being used, its
/// version, and what it is for.
enum WorkspaceAppRowText {
    @MainActor
    static func detail(of app: WorkspaceApp) -> String {
        detail(status: app.lifecycleStatus, version: app.latestVersionNumber, description: app.appDescription)
    }

    static func detail(status: WorkspaceAppLifecycleStatus, version: Int, description: String) -> String {
        [
            state(status),
            version > 0 ? "Version \(version)" : nil,
            description.trimmingCharacters(in: .whitespacesAndNewlines)
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Nil for an app that is ready to use.
    private static func state(_ status: WorkspaceAppLifecycleStatus) -> String? {
        switch status {
        case .published: nil
        case .draft: "Draft"
        case .disabled: "Disabled"
        case .blocked: "Needs setup"
        }
    }
}

/// Import and library of the Apps page.
struct WorkspaceAppInstallSheets: ViewModifier {
    let workspace: Workspace
    @Binding var isImporting: Bool
    @Binding var isBrowsingLibrary: Bool
    let onInstalled: (WorkspaceApp) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isImporting) {
                WorkspaceAppImportReviewView(
                    workspace: workspace,
                    onInstalled: { app in
                        isImporting = false
                        onInstalled(app)
                    },
                    onCancel: { isImporting = false }
                )
            }
            .sheet(isPresented: $isBrowsingLibrary) {
                WorkspaceAppPackageLibraryView(
                    workspace: workspace,
                    onInstalled: { app in
                        isBrowsingLibrary = false
                        onInstalled(app)
                    },
                    onCancel: { isBrowsingLibrary = false }
                )
            }
    }
}
