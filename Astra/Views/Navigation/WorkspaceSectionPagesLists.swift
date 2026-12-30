import AppKit
import SwiftData
import SwiftUI
import ASTRACore
import ASTRAModels
import ASTRAPersistence

// MARK: - Capabilities

/// The Capabilities page when nobody else loads its rows.
struct WorkspaceCapabilitiesLoadingPage: View {
    let workspace: Workspace
    let onManage: () -> Void

    @State private var rows: [WorkspaceHomeCapabilityRow]?

    var body: some View {
        WorkspaceCapabilitiesPage(workspace: workspace, rows: rows, onManage: onManage)
            .modifier(WorkspaceCapabilityRowsLoader(workspace: workspace, rows: $rows))
    }
}

struct WorkspaceCapabilitiesPage: View {
    let workspace: Workspace
    /// Nil until they are known. The page then shows no list and does not say
    /// that it is empty.
    let rows: [WorkspaceHomeCapabilityRow]?
    let onManage: () -> Void

    var body: some View {
        if workspace.isLive { liveBody } else { Color.clear }
    }

    private var liveBody: some View {
        let listed = rows ?? []
        let unlisted = rows == nil
            ? 0 : WorkspaceHomeCapabilityRow.unlistedEnabledCount(in: workspace, rows: listed)
        let hasAny = !listed.isEmpty || unlisted > 0
        let copy = WorkspaceSectionPageCopy.capabilities

        return WorkspacePage {
            WorkspacePageHeader(title: copy.title, detail: copy.detail(isEmpty: rows != nil && !hasAny)) {
                WorkspaceSectionAddButton(title: copy.addTitle, symbolName: nil, action: onManage)
            }
            if hasAny {
                WorkspacePageCard {
                    ForEach(listed) { row in
                        WorkspaceSectionRow(
                            isFirst: row.id == listed.first?.id,
                            symbolName: row.icon.isEmpty ? WorkspaceSection.capabilities.symbolName : row.icon,
                            title: row.name,
                            detail: row.summary
                        )
                    }
                    if unlisted > 0 {
                        if !listed.isEmpty { Divider() }
                        Text(WorkspaceSectionPageCopy.unlistedCapabilities(unlisted, besideRows: !listed.isEmpty))
                            .font(Stanford.ui(13))
                            .foregroundStyle(Stanford.textSecondary)
                            .frame(minHeight: WorkspacePageLayout.rowHeight)
                    }
                }
            }
        }
    }
}

// MARK: - Folders

struct WorkspaceFoldersPage: View {
    let workspace: Workspace
    /// Goes up when a server was added or changed elsewhere.
    let serversReloadTrigger: Int
    let onAddServer: (() -> Void)?

    @Environment(\.modelContext) private var modelContext
    /// Nil until they are read.
    @State private var servers: [SSHConnection]?
    @State private var pendingRemoval: PendingWorkspaceSetupDeletion?
    @State private var refusal: String?

    private struct ServersLoadKey: Hashable {
        let path: String
        let reload: Int
    }

    var body: some View {
        if workspace.isLive { liveBody } else { Color.clear }
    }

    private var liveBody: some View {
        let folders = WorkspaceFolderEditing.rows(of: workspace)
        let copy = WorkspaceSectionPageCopy.folders
        let loadKey = ServersLoadKey(path: workspace.primaryPath, reload: serversReloadTrigger)

        return WorkspacePage {
            WorkspacePageHeader(title: copy.title, detail: copy.detail(isEmpty: folders.isEmpty)) {
                WorkspaceSectionAddButton(title: copy.addTitle) {
                    refusal = WorkspaceFolderEditing.chooseFolder(for: workspace, modelContext: modelContext)
                }
            }
            if !folders.isEmpty {
                WorkspacePageCard {
                    ForEach(folders, id: \.path) { folder in
                        folderRow(folder, isFirst: folder.path == folders.first?.path)
                    }
                }
            }
            if let servers {
                WorkspaceServersPart(servers: servers, onAdd: onAddServer)
            }
        }
        .task(id: loadKey) {
            let loaded = await Self.loadServers(workspacePath: loadKey.path)
            guard !Task.isCancelled else { return }
            servers = loaded
        }
        .workspaceSetupDeletionDialog($pendingRemoval)
        .workspaceFolderRefusalAlert($refusal)
    }

    private func folderRow(_ folder: WorkspaceFolderDetailRowPresentation, isFirst: Bool) -> some View {
        WorkspaceSectionRow(
            isFirst: isFirst,
            symbolName: WorkspaceSection.folders.symbolName,
            title: folder.title,
            detail: folder.path,
            detailIsPath: true
        ) {
            HStack(spacing: 4) {
                if !folder.canRemove {
                    Text("Main folder")
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .padding(.trailing, 4)
                }
                WorkspaceSectionRowButton(symbolName: "doc.on.doc", help: folder.copyPathHelp) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(folder.path, forType: .string)
                }
                if folder.canRemove {
                    WorkspaceSectionRowButton(symbolName: "trash", help: "Remove folder") {
                        pendingRemoval = WorkspaceFolderEditing.removal(
                            of: folder.path, from: workspace, modelContext: modelContext
                        )
                    }
                }
            }
        }
    }

    /// Reads the workspace's server file off the main actor. It uses the reader
    /// that does not move an old file, because the task composer or the details
    /// column can be reading, and moving, the same one.
    private static func loadServers(workspacePath: String) async -> [SSHConnection] {
        guard !workspacePath.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            SSHConnectionManager.loadForExport(workspacePath: workspacePath)
        }.value
    }
}

/// Remote servers, below the folders. Without one it is a sentence and a verb,
/// not an empty card.
struct WorkspaceServersPart: View {
    let servers: [SSHConnection]
    let onAdd: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(WorkspaceSectionPageCopy.serversTitle)
                    .font(Stanford.ui(15, weight: .semibold))
                    .foregroundStyle(Stanford.black)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if let onAdd {
                    WorkspacePageVerb(servers.isEmpty ? "Connect server" : "Add server", action: onAdd)
                }
            }
            if servers.isEmpty {
                Text(WorkspaceSectionPageCopy.serversEmptyDetail)
                    .font(Stanford.ui(13))
                    .foregroundStyle(Stanford.textSecondary)
            } else {
                WorkspacePageCard {
                    ForEach(servers) { server in
                        WorkspaceSectionRow(
                            isFirst: server.id == servers.first?.id,
                            symbolName: "network",
                            title: WorkspaceRemoteServerText.title(server),
                            detail: WorkspaceRemoteServerText.detail(server),
                            detailIsPath: true
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Apps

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

    var body: some View {
        let copy = WorkspaceSectionPageCopy.apps

        WorkspacePage {
            WorkspacePageHeader(title: copy.title, detail: copy.detail(isEmpty: apps.isEmpty)) {
                // One button for every way to get an app: a click builds one,
                // its arrow offers the two that bring in a finished one.
                Menu {
                    Button("Import app…", action: onImport)
                    Button("Browse library…", action: onBrowseLibrary)
                } label: {
                    Label(copy.addTitle, systemImage: "plus")
                } primaryAction: {
                    onNewApp()
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .fixedSize()
                .help("Build an app, or open the menu to import one")
            }
            if !apps.isEmpty {
                WorkspacePageCard {
                    ForEach(apps) { app in
                        WorkspaceSectionRow(
                            isFirst: app.id == apps.first?.id,
                            symbolName: app.icon.isEmpty ? WorkspaceSection.apps.symbolName : app.icon,
                            title: app.name,
                            detail: app.appDescription.trimmingCharacters(in: .whitespacesAndNewlines),
                            onOpen: { onOpen(app) }
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Routines

struct WorkspaceRoutinesPage: View {
    let workspace: Workspace
    let onNew: (() -> Void)?
    let onEdit: ((TaskSchedule) -> Void)?

    var body: some View {
        if workspace.isLive { liveBody } else { Color.clear }
    }

    private var liveBody: some View {
        let routines = WorkspaceRoutineList.sorted(workspace)
        let copy = WorkspaceSectionPageCopy.routines

        return WorkspacePage {
            WorkspacePageHeader(title: copy.title, detail: copy.detail(isEmpty: routines.isEmpty)) {
                if let onNew {
                    WorkspaceSectionAddButton(title: copy.addTitle, action: onNew)
                }
            }
            if !routines.isEmpty {
                WorkspacePageCard {
                    ForEach(routines) { routine in
                        WorkspaceRoutineRow(
                            routine: routine,
                            isFirst: routine.id == routines.first?.id,
                            onEdit: { onEdit?(routine) }
                        )
                    }
                }
            }
        }
    }
}

private struct WorkspaceRoutineRow: View {
    let routine: TaskSchedule
    let isFirst: Bool
    let onEdit: () -> Void

    var body: some View {
        WorkspaceSectionRow(
            isFirst: isFirst,
            symbolName: WorkspaceSection.routines.symbolName,
            title: routine.name,
            detail: routine.frequencySummary,
            isDimmed: !routine.isEnabled,
            onOpen: onEdit
        ) {
            HStack(spacing: 12) {
                if routine.fireCount > 0 {
                    Text("\(routine.fireCount) \(routine.fireCount == 1 ? "run" : "runs")")
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                        .lineLimit(1)
                }
                Toggle(isOn: Binding(
                    get: { routine.isEnabled },
                    set: { _ in WorkspaceRoutineList.toggle(routine) }
                )) {
                    Text(routine.name)
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Stanford.lagunita)
                .help(routine.isEnabled ? "Turn off" : "Turn on")
            }
        }
    }
}
