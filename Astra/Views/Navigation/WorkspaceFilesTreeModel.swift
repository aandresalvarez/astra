import Foundation
import Observation
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What the tree of a workspace shows: its files, the files of the open task,
/// its servers, and the answer to a search. It reads everything away from the
/// main actor and keeps no file state of its own: each read replaces the last.
@MainActor
@Observable
final class WorkspaceFilesTreeModel {
    /// As many hits as the Files shelf lists.
    nonisolated static let searchLimit = 80

    /// Nil until something is known about the folders.
    private(set) var snapshot: WorkspaceFileIndexSnapshot?
    private(set) var contents = WorkspaceFilesContents.empty
    private(set) var isReading = false
    private(set) var task = WorkspaceFilesTaskPlaces()
    private(set) var taskContents = WorkspaceFilesContents.empty
    private(set) var servers: [SSHConnection] = []
    /// Nil while nothing is searched.
    private(set) var searchResult: WorkspaceFileSearch.Result?

    /// How many files a search goes through when a read stopped at its limit.
    var partialCount: Int? {
        contents.isPartial || taskContents.isPartial ? contents.fileCount + taskContents.fileCount : nil
    }

    @ObservationIgnored private let source: any WorkspaceFilesSource
    @ObservationIgnored private let store: WorkspaceFileIndexStore
    @ObservationIgnored private var taskID: UUID?
    @ObservationIgnored private var searchWords: [String] = []
    @ObservationIgnored private var readCount = 0
    @ObservationIgnored private var searchCount = 0

    init(source: any WorkspaceFilesSource = WorkspaceFilesIndexSource(), store: WorkspaceFileIndexStore = .shared) {
        self.source = source
        self.store = store
    }

    // MARK: Folders

    /// Shows what an earlier read left, then reads the folders again.
    func read(_ places: WorkspaceFilesPlaces, reason: String) async {
        readCount += 1
        let read = readCount
        isReading = true
        // A cancelled read ends here too, unless a newer one has begun.
        defer { if read == readCount { isReading = false } }

        if let cached = await source.cachedFiles(in: places) {
            guard await show(cached, for: read) else { return }
        }
        guard !Task.isCancelled else { return }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let fresh = await source.files(in: places)
        guard await show(fresh, for: read) else { return }
        FilesShelfResponsivenessTelemetry.logIndexScan(
            durationMilliseconds: PerformanceTelemetry.elapsedMilliseconds(since: startedAt),
            fileScope: ShelfFileNavigatorScope.workspace.rawValue,
            rootCount: fresh.roots.count,
            nodeCount: fresh.nodes.count,
            errorCount: fresh.errors.count,
            isTruncated: fresh.isTruncated,
            reason: reason,
            taskID: nil
        )
    }

    /// False when the read is no longer wanted.
    private func show(_ snapshot: WorkspaceFileIndexSnapshot, for read: Int) async -> Bool {
        guard !Task.isCancelled, read == readCount else { return false }
        let contents = await Self.contents(of: snapshot)
        guard !Task.isCancelled, read == readCount else { return false }
        self.snapshot = snapshot
        if self.contents != contents { self.contents = contents }
        await searchAgain()
        return true
    }

    func isFound(_ folder: WorkspaceFilesFolder) -> Bool {
        snapshot?.roots.contains { $0.id == folder.id } ?? true
    }

    func role(of folder: WorkspaceFilesFolder) -> WorkspaceFilesFolderRole {
        WorkspaceFilesFolderRole(
            folder: folder, isFound: isFound(folder), isReadOnly: task.readOnlyPaths.contains(folder.path)
        )
    }

    /// Why a folder shows no files, when the disk refused it.
    func isUnreadable(_ folder: WorkspaceFilesFolder) -> Bool {
        snapshot?.errors.contains { $0.rootID == folder.id } ?? false
    }

    // MARK: The open task

    /// `attachments` are the files that the person added to the conversation.
    func readTask(_ task: AgentTask?, in workspace: Workspace, attachments: [String], includeHidden: Bool) async {
        if taskID != task?.id {
            // The files of another task must not stay while these are read.
            taskID = task?.id
            show(WorkspaceFilesTaskPlaces(), .empty)
        }
        guard let task else { return }
        guard var places = await WorkspaceFilesReader.taskPlaces(of: task, in: workspace) else { return }
        places.roots = ShelfAttachmentRootResolver.merging(
            await ShelfAttachmentRootResolver.resolve(paths: attachments), into: places.roots
        )
        guard !Task.isCancelled else { return }
        let files = await store.refreshedSnapshot(roots: places.roots, includeHidden: includeHidden)
        let contents = await Self.contents(of: files)
        guard !Task.isCancelled else { return }
        show(places, contents)
        await searchAgain()
    }

    private func show(_ places: WorkspaceFilesTaskPlaces, _ contents: WorkspaceFilesContents) {
        if task != places { task = places }
        if taskContents != contents { taskContents = contents }
    }

    // MARK: Servers

    func readServers(workspacePath: String) async {
        let loaded = await WorkspaceFilesReader.servers(workspacePath: workspacePath)
        guard !Task.isCancelled, servers != loaded else { return }
        servers = loaded
    }

    // MARK: Search

    func search(_ text: String) async {
        searchWords = WorkspaceFileSearch.words(in: text)
        await searchAgain()
    }

    /// Also after a read: an open search has to find the new files.
    private func searchAgain() async {
        searchCount += 1
        let search = searchCount
        guard !searchWords.isEmpty else {
            if searchResult != nil { searchResult = nil }
            return
        }
        let words = searchWords
        let nodes = taskContents.nodes + contents.nodes
        let roots = task.roots + (snapshot?.roots ?? [])
        let result = await Task.detached(priority: .userInitiated) {
            WorkspaceFileSearch.result(for: words, in: nodes, roots: roots, limit: Self.searchLimit)
        }.value
        guard search == searchCount, searchResult != result else { return }
        searchResult = result
    }

    private static func contents(of snapshot: WorkspaceFileIndexSnapshot) async -> WorkspaceFilesContents {
        await Task.detached(priority: .userInitiated) {
            WorkspaceFilesContents(nodes: snapshot.nodes, isPartial: snapshot.isTruncated)
        }.value
    }
}
