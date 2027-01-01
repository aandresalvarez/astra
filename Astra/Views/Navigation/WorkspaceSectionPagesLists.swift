import SwiftData
import SwiftUI
import ASTRAModels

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

// MARK: - Routines

struct WorkspaceRoutinesPage: View {
    let workspace: Workspace
    let onNew: (() -> Void)?
    let onEdit: ((TaskSchedule) -> Void)?
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        if workspace.isLive { liveBody } else { Color.clear }
    }

    private var liveBody: some View {
        let routines = WorkspaceRoutineList.sorted(workspace)
        let copy = WorkspaceSectionPageCopy.routines

        return WorkspacePage {
            WorkspacePageHeader(
                title: copy.title, detail: copy.detail(isEmpty: routines.isEmpty, isArchived: isArchived)
            ) {
                if let onNew, !isArchived {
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
    @Environment(\.isWorkspaceArchived) private var isArchived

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
                if !isArchived {
                    toggle
                } else if !routine.isEnabled {
                    // The ones that were on run again after the restore.
                    Text("Off")
                        .font(Stanford.ui(13))
                        .foregroundStyle(Stanford.textSecondary)
                }
            }
        }
    }

    private var toggle: some View {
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
