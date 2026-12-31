import SwiftData
import SwiftUI
import ASTRAModels
import ASTRAPersistence

/// The folders of a workspace with their files, and its servers. The Files page
/// has it on the left, and the Files tab of the shelf is only this.
struct WorkspaceFilesTreeView: View {
    let workspace: Workspace
    /// The open task, whose own files then come first.
    var task: AgentTask?
    let state: WorkspaceFilesState
    let selectedPath: String?
    var place = WorkspaceFilesTreePlace.page
    var serversReloadTrigger = 0
    var onAddServer: (() -> Void)?
    var onOpenGeneratedFile: ((String) -> Void)?
    let onOpen: (URL) -> Void

    @State private var showsHiddenFiles = WorkspaceFilesPreferences().showsHiddenFiles

    var body: some View {
        // The body can run once more after a deletion, and then reading the
        // folders traps. So they are read here, after the check.
        if workspace.isLive {
            WorkspaceFilesTreeContent(
                workspace: workspace,
                task: task?.isLive == true ? task : nil,
                places: WorkspaceFilesPlaces(
                    primaryPath: workspace.primaryPath,
                    additionalPaths: workspace.additionalPaths,
                    includeHidden: showsHiddenFiles
                ),
                state: state,
                selectedPath: selectedPath,
                place: place,
                serversReloadTrigger: serversReloadTrigger,
                showsHiddenFiles: Binding(
                    get: { showsHiddenFiles },
                    set: {
                        showsHiddenFiles = $0
                        WorkspaceFilesPreferences().showsHiddenFiles = $0
                    }
                ),
                onAddServer: onAddServer,
                onOpenGeneratedFile: onOpenGeneratedFile,
                onOpen: onOpen
            )
            .id(workspace.id)
        } else {
            Color.clear
        }
    }
}

enum WorkspaceFilesTreePlace {
    case page
    case shelf

    var padding: CGFloat { self == .page ? 12 : 16 }
}

private struct WorkspaceFilesTreeContent: View {
    let workspace: Workspace
    let task: AgentTask?
    let places: WorkspaceFilesPlaces
    let state: WorkspaceFilesState
    let selectedPath: String?
    let place: WorkspaceFilesTreePlace
    let serversReloadTrigger: Int
    @Binding var showsHiddenFiles: Bool
    let onAddServer: (() -> Void)?
    let onOpenGeneratedFile: ((String) -> Void)?
    let onOpen: (URL) -> Void

    @Environment(\.modelContext) private var modelContext
    /// Its folders and servers stay as they are.
    @Environment(\.isWorkspaceArchived) private var isArchived
    @State private var model = WorkspaceFilesTreeModel()
    @State private var searchText = ""
    @State private var refreshCount = 0
    @State private var attachments: [String] = []
    @State private var pendingRemoval: PendingWorkspaceSetupDeletion?
    @State private var refusal: String?

    private struct FilesKey: Hashable {
        let places: WorkspaceFilesPlaces
        let refresh: Int
        /// A run that starts or ends can have changed the folders.
        let taskStatus: String?
    }

    private struct TaskKey: Hashable {
        let taskID: UUID?
        let attachments: [String]
        let files: FilesKey
    }

    private struct ServersKey: Hashable {
        let path: String
        let reload: Int
    }

    var body: some View {
        let filesKey = FilesKey(places: places, refresh: refreshCount, taskStatus: task?.status.rawValue)
        VStack(spacing: 0) {
            WorkspaceFilesSearchField(text: $searchText, place: place, onSubmit: openBestHit)
                .padding(place.padding)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let result = model.searchResult {
                        hits(result)
                    } else {
                        folders
                    }
                }
                .padding(.horizontal, place.padding)
                .padding(.bottom, 12)
            }
            footer
        }
        .task(id: filesKey) {
            await model.read(places, reason: refreshCount == 0 ? "files_tree" : "files_tree_refresh")
        }
        .task(id: TaskKey(taskID: task?.id, attachments: attachments, files: filesKey)) {
            await model.readTask(
                task, in: workspace, attachments: attachments, includeHidden: places.includeHidden
            )
        }
        .task(id: ServersKey(path: places.primaryPath, reload: serversReloadTrigger)) {
            await model.readServers(workspacePath: places.primaryPath)
        }
        .task(id: searchText) {
            // Clearing shows the tree at once; typing waits for a pause.
            if !searchText.isEmpty {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
            }
            await model.search(searchText)
        }
        .shelfAttachmentHistory(task: task) { _, paths in
            if attachments != paths { attachments = paths }
        }
        .workspaceSetupDeletionDialog($pendingRemoval)
        .workspaceFolderRefusalAlert($refusal)
    }

    // MARK: Folders

    @ViewBuilder
    private var folders: some View {
        let ofTask = WorkspaceFilesTree.taskRows(
            of: model.task.roots, in: model.taskContents, openDirectoryIDs: state.openDirectoryIDs
        )
        if !ofTask.rows.isEmpty {
            group(id: Self.taskGroupID, title: "This task", detail: "Its results and the files you gave it",
                  symbolName: "tray.full", menu: nil) {
                rows(ofTask.rows, hasMore: ofTask.hasMore, groupID: Self.taskGroupID)
            }
        }
        ForEach(places.listedFolders) { folder in
            folderGroup(folder)
        }
        if model.snapshot?.isTruncated == true {
            WorkspaceFilesNote(
                text: "Only the first \(model.contents.nodes.count.formatted()) items are listed. Add a smaller folder to see the rest."
            )
        }
        if !model.servers.isEmpty {
            group(id: Self.serversGroupID, title: "Servers", detail: "Tasks can run commands on them",
                  symbolName: "network", menu: nil) {
                ForEach(model.servers) { server in
                    WorkspaceFilesServerRow(server: server)
                }
            }
        }
    }

    private static let taskGroupID = "task"
    private static let serversGroupID = "servers"

    private func folderGroup(_ folder: WorkspaceFilesFolder) -> some View {
        let role = model.role(of: folder)
        return group(
            id: folder.id, title: folder.title, detail: role.text, isWarning: role == .notFound,
            symbolName: "folder", help: folder.path, menu: WorkspaceFilesFolderMenu(
                folder: folder,
                isFound: role != .notFound,
                onRemove: folder.canRemove && !isArchived ? {
                    pendingRemoval = WorkspaceFolderEditing.removal(
                        of: folder.path, from: workspace, modelContext: modelContext
                    )
                } : nil
            )
        ) {
            let listed = WorkspaceFilesTree.rows(
                under: folder.id, in: model.contents, openDirectoryIDs: state.openDirectoryIDs
            )
            if !listed.rows.isEmpty {
                rows(listed.rows, hasMore: listed.hasMore, groupID: folder.id)
            } else if role == .notFound {
                EmptyView()
            } else if model.isUnreadable(folder) {
                WorkspaceFilesNote(text: "This folder could not be read.", isWarning: true)
            } else if let snapshot = model.snapshot {
                if !model.isReading {
                    WorkspaceFilesNote(text: WorkspaceFilesTree.noteWithoutRows(for: folder.id, in: snapshot))
                }
            } else {
                WorkspaceFilesNote(text: "Reading…")
            }
        }
    }

    private func group<Rows: View>(
        id: String,
        title: String,
        detail: String,
        isWarning: Bool = false,
        symbolName: String,
        help: String = "",
        menu: WorkspaceFilesFolderMenu?,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        let isOpen = !state.closedFolderIDs.contains(id)
        return VStack(alignment: .leading, spacing: 0) {
            WorkspaceFilesFolderRow(
                title: title, detail: detail, isWarning: isWarning, symbolName: symbolName,
                help: help, isOpen: isOpen, menu: menu, onToggle: { state.toggleFolder(id) }
            )
            if isOpen { rows() }
        }
        .padding(.bottom, WorkspaceFilesTreeLayout.groupSpacing)
    }

    @ViewBuilder
    private func rows(_ rows: [WorkspaceFilesTreeRow], hasMore: Bool, groupID: String) -> some View {
        ForEach(rows) { row in
            WorkspaceFilesNodeRow(
                row: row,
                isSelected: !row.node.isDirectory && row.node.path == selectedPath,
                onOpenGeneratedFile: onOpenGeneratedFile
            ) {
                if row.node.isDirectory {
                    state.toggleDirectory(WorkspaceFilesTree.directoryID(of: row.node))
                } else {
                    onOpen(URL(fileURLWithPath: row.node.path))
                }
            }
        }
        if hasMore {
            WorkspaceFilesNote(text: "The first \(WorkspaceFilesTree.rowLimit) items. Find a file by its name to see others.")
        }
    }

    // MARK: Search

    @ViewBuilder
    private func hits(_ result: WorkspaceFileSearch.Result) -> some View {
        if result.hits.isEmpty {
            // Until the folders are read, a file can still turn up.
            WorkspaceFilesNote(
                text: model.isReading ? "Reading…" : WorkspaceFileSearch.nothingFound(partialCount: model.partialCount)
            )
        }
        ForEach(result.hits) { hit in
            WorkspaceFilesHitRow(hit: hit, isSelected: hit.id == selectedPath) { open(hit) }
        }
        if result.hasMore {
            WorkspaceFilesNote(text: "The best \(WorkspaceFilesTreeModel.searchLimit) matches. Type more to see others.")
        }
    }

    private func openBestHit() {
        if let hit = model.searchResult?.hits.first { open(hit) }
    }

    private func open(_ hit: WorkspaceFileHit) {
        // So that the file is in sight when the search is cleared.
        if let node = (model.taskContents.nodes + model.contents.nodes).first(where: { $0.path == hit.id }) {
            state.openDirectoryIDs.formUnion(WorkspaceFilesTree.directoryIDs(above: node))
            state.closedFolderIDs.remove(node.rootID)
        }
        onOpen(hit.url)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if !isArchived {
                WorkspacePageVerb(WorkspaceFolderPresentation.addFolderActionTitle) {
                    refusal = WorkspaceFolderEditing.chooseFolder(for: workspace, modelContext: modelContext)
                }
            }
            Spacer(minLength: 0)
            Menu {
                if let onAddServer, !isArchived {
                    Button("Add server…", systemImage: "network", action: onAddServer)
                    Divider()
                }
                Button("Read the folders again", systemImage: "arrow.clockwise") { refreshCount += 1 }
                Toggle("Show hidden files", isOn: $showsHiddenFiles)
            } label: {
                WorkspaceFilesMenuLabel()
            }
            .workspaceFilesMenu(help: "Server and list options")
        }
        .padding(.horizontal, place.padding + 4)
        .frame(height: WorkspaceFilesTreeLayout.footerHeight)
    }
}
