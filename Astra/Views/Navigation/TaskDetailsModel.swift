import Foundation
import Observation
import SwiftData
import ASTRACore
import ASTRAModels
import ASTRAPersistence

/// What the column loads. It outlives a change of task, so each fact is kept
/// with what it is about, and a view asks for the facts of its own task.
@MainActor
@Observable
final class TaskDetailsModel {
    let outputs: TaskDetailsOutputsLoader
    private(set) var docker: WorkspaceDockerViewModel

    /// Checkouts the person looked at, the newest last. Going back to a task
    /// shows what is known about its checkout while git is asked again.
    private var checkouts: [Checkout] = []
    /// Why the worktree of a task cannot be used.
    private var worktreeProblem: (task: PersistentIdentifier, text: String)?
    /// The draft that can still go to another checkout.
    private var choosingTask: PersistentIdentifier?
    /// The task whose container the docker model shows. Nil when nothing
    /// defines a container.
    private var containerTask: PersistentIdentifier?
    private var containerFolders: (folders: Folders, hasContainers: Bool)?
    /// The task beside which the person opened the field for an image.
    private var imageTask: PersistentIdentifier?
    /// Where new work of the workspace starts, while the person looks at it.
    /// Its own model: the other one is about the open task, and changes that.
    private var newWork: (workspace: PersistentIdentifier, docker: WorkspaceDockerViewModel)?
    private var servers: (workspacePath: String, connections: [SSHConnection])?
    /// The task whose page should show what its next message sends.
    private(set) var contextPreviewTask: PersistentIdentifier?

    /// What the docker model holds, also while no column is on screen.
    @ObservationIgnored private var containerOwner: (task: AgentTask?, workspace: Workspace)?
    @ObservationIgnored private var columnsOnScreen = 0
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var saveObserver: NSObjectProtocol?

    /// The task that was asked for last.
    @ObservationIgnored private var wantedContainerTask: PersistentIdentifier?
    @ObservationIgnored private let makeGit: @MainActor () -> WorkspaceGitViewModel
    @ObservationIgnored private let makeDocker: @MainActor () -> WorkspaceDockerViewModel
    @ObservationIgnored private let findContainers: @Sendable (Folders) async -> Bool

    /// Each kept checkout can hold a pull request draft, so a few are enough.
    private static let keptCheckouts = 4

    struct Folders: Equatable, Sendable {
        let primaryPath: String
        let additionalPaths: [String]

        @MainActor
        init(_ workspace: Workspace) {
            primaryPath = workspace.primaryPath
            additionalPaths = workspace.additionalPaths
        }
    }

    @MainActor
    private struct Checkout {
        var key: TaskDetailsCheckout
        var task: AgentTask
        var workspace: Workspace
        let git: WorkspaceGitViewModel

        /// Closing it now would lose what the person asked for.
        var isBusy: Bool { git.isSyncing || git.isSuggestingCommit || holdsDraft }

        /// The git model throws a draft away when it is given another task, so
        /// until then this is only for the task that asked.
        var holdsDraft: Bool { git.isSuggestingPR || git.prDraft != nil }

        func isOf(_ task: AgentTask) -> Bool { self.task.persistentModelID == task.persistentModelID }
    }

    init(
        outputs: TaskDetailsOutputsLoader? = nil,
        makeDocker: @escaping @MainActor () -> WorkspaceDockerViewModel = { WorkspaceDockerViewModel() },
        makeGit: @escaping @MainActor () -> WorkspaceGitViewModel = { WorkspaceGitViewModel() },
        findContainers: @escaping @Sendable (Folders) async -> Bool = { await TaskDetailsModel.searchForContainers($0) }
    ) {
        self.outputs = outputs ?? TaskDetailsOutputsLoader()
        self.makeDocker = makeDocker
        docker = makeDocker()
        self.makeGit = makeGit
        self.findContainers = findContainers
    }

    deinit { if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) } }

    // MARK: - Changes

    /// The repository of this task. The one of another checkout never comes
    /// back from here, also not for the moment before its own is asked.
    func git(for task: AgentTask, in workspace: Workspace) -> WorkspaceGitViewModel? {
        // The person can move a draft to another checkout from an open popover,
        // which must stay: it is still the same task.
        if let current = checkouts.last, current.isOf(task) { return current.git }
        let key = TaskDetailsCheckout(task: task, workspace: workspace)
        return checkout(of: task, in: key).flatMap { $0.key == key ? $0.git : nil }
    }

    private func checkout(of task: AgentTask, in key: TaskDetailsCheckout) -> Checkout? {
        checkouts.last { $0.isOf(task) && ($0.key == key || $0.holdsDraft) }
            ?? checkouts.last { $0.key == key && !$0.holdsDraft }
    }

    func loadChanges(of task: AgentTask, in workspace: Workspace, isActive: Bool) async {
        watchDeletions()
        let git = select(task, in: workspace)
        git.setup(for: workspace, selectedTask: task)
        isPaused = !isActive
        if isPaused { git.pauseRefresh() }
        checkWorktree()
        await finishFirstLook(git)
    }

    func worktreeProblem(of task: AgentTask) -> String? {
        worktreeProblem?.task == task.persistentModelID ? worktreeProblem?.text : nil
    }

    func canChooseCheckout(for task: AgentTask) -> Bool {
        task.status == .draft && choosingTask == task.persistentModelID
    }

    /// The folder can go and come back at any time, so as often as git is
    /// asked. Ends when the column goes to another task.
    func watchWorktree(of task: AgentTask, every pause: Duration = .seconds(30)) async {
        while checkouts.last?.isOf(task) == true {
            do { try await Task.sleep(for: pause) } catch { return }
            if !isPaused, checkouts.last?.isOf(task) == true { checkWorktree() }
        }
    }

    /// Not while drawing, because it asks the store and the disk. The git model
    /// answers for the task it was set up for, which is that of the checkout.
    private func checkWorktree() {
        guard let checkout = checkouts.last, checkout.task.isLive else { return }
        let choosing = checkout.git.canChangeActiveCodePath ? checkout.task.persistentModelID : nil
        if choosing != choosingTask { choosingTask = choosing }
        let text = checkout.git.unavailableWorktreeMessage
        guard text != worktreeProblem(of: checkout.task) else { return }
        worktreeProblem = text.map { (checkout.task.persistentModelID, $0) }
    }

    private func select(_ task: AgentTask, in workspace: Workspace) -> WorkspaceGitViewModel {
        let key = TaskDetailsCheckout(task: task, workspace: workspace)
        let current = checkouts.last.flatMap { $0.isOf(task) ? $0 : nil }
        let known = checkout(of: task, in: key)
        // A draft that moves keeps its model, and so its open popover, unless a
        // commit or a push is on its way where it goes.
        var entry = (known?.isBusy == true ? known : current ?? known)
            ?? Checkout(key: key, task: task, workspace: workspace, git: makeGit())
        entry.key = key
        entry.task = task
        entry.workspace = workspace
        if let last = checkouts.last, last.git !== entry.git { last.git.pauseRefresh() }

        var next = checkouts.filter { $0.git !== entry.git && ($0.key != key || $0.isBusy) }
        while next.count >= Self.keptCheckouts, let old = next.firstIndex(where: { !$0.isBusy }) { next.remove(at: old) }
        next.append(entry)
        checkouts = next
        return entry.git
    }

    /// One status refresh runs at a time in the app, and one that meets another
    /// is skipped until the next tick, half a minute later. A checkout nobody
    /// looked at before would stay without facts for so long.
    private func finishFirstLook(_ git: WorkspaceGitViewModel) async {
        for _ in 0..<40 where git.currentBranch.isEmpty {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard checkouts.last?.git === git else { return }
            guard git.selectedRepository != nil else { continue }
            await git.waitForPendingRefresh()
            if !Task.isCancelled, git.currentBranch.isEmpty { await git.refreshRepoDetails(force: true) }
            return
        }
    }

    // MARK: - Runs in

    /// The container rows, when they are about this task.
    func containers(for task: AgentTask) -> WorkspaceDockerViewModel? {
        containerTask == task.persistentModelID ? docker : nil
    }

    /// `looksAgain` also reads the project's folders again.
    func loadContainers(of task: AgentTask, in workspace: Workspace, looksAgain: Bool = false) async {
        guard task.isLive, workspace.isLive else { return }
        watchDeletions()
        let id = task.persistentModelID
        if wantedContainerTask != id { imageTask = nil }
        wantedContainerTask = id
        if containerTask != id {
            containerTask = nil
            newWork = nil
            // Reads no files and asks nothing of Docker. A task without a
            // container needs it too, for the image that a person names.
            docker.show(workspace, selectedTask: task)
            containerOwner = (task, workspace)
        }
        var hasContainers = Self.namesContainer(task, workspace)
        if !hasContainers {
            let folders = Folders(workspace)
            if let known = containerFolders, known.folders == folders, !looksAgain {
                hasContainers = known.hasContainers
            } else {
                hasContainers = await findContainers(folders)
                guard !Task.isCancelled else { return }
                containerFolders = (folders, hasContainers)
                // The person can be at another task by now.
                guard wantedContainerTask == id, task.isLive, workspace.isLive else { return }
            }
        }
        guard hasContainers else {
            containerTask = nil
            return
        }
        docker.setup(for: workspace, selectedTask: task)
        containerOwner = (task, workspace)
        containerTask = id
        newWorkContainers(for: workspace)?.setup(for: workspace)
    }

    /// Also one the workspace used before it went back to this Mac.
    private static func namesContainer(_ task: AgentTask, _ workspace: Workspace) -> Bool {
        WorkspaceRailEnvironmentLifecycle.needsContainerRows(
            workspaceHasContainers: ExecutionEnvironmentStore.container(in: workspace.activeExecutionEnvironmentJSON) != nil,
            task: task
        )
    }

    /// Whether "Run in a container…" needs a row of its own: there is no menu
    /// that could hold it, and it is known that none will come.
    func needsImageRow(for task: AgentTask, in workspace: Workspace) -> Bool {
        if containers(for: task) != nil { return docker.presentation?.options.isEmpty ?? false }
        return !Self.namesContainer(task, workspace)
            && containerFolders?.folders == Folders(workspace) && containerFolders?.hasContainers == false
    }

    /// The field is about the workspace, but it stays beside the task where the
    /// person opened it. Only an image on its way goes with them.
    func showsImageField(for task: AgentTask, in workspace: Workspace) -> Bool {
        docker.showsImageComposer(for: workspace)
            && (imageTask == task.persistentModelID || docker.imageRequests[workspace.id] != nil)
    }

    func nameImage(for task: AgentTask, in workspace: Workspace) {
        imageTask = task.persistentModelID
        docker.openImageComposer(for: workspace)
    }

    func newWorkContainers(for workspace: Workspace) -> WorkspaceDockerViewModel? {
        newWork?.workspace == workspace.persistentModelID ? newWork?.docker : nil
    }

    /// Only when the person opens the row: a look at the container of new work
    /// also gets it ready, which can be a long download.
    func showNewWork(_ isShown: Bool, in workspace: Workspace) {
        guard isShown, workspace.isLive else {
            newWork = nil
            return
        }
        let docker = makeDocker()
        docker.setup(for: workspace)
        newWork = (workspace.persistentModelID, docker)
    }

    /// Detached: a folder that waits for a permission can hold this for good.
    nonisolated static func searchForContainers(_ folders: Folders) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            !DockerWorkspaceDiscoveryService.candidates(
                primaryPath: folders.primaryPath, additionalPaths: folders.additionalPaths
            ).isEmpty
        }.value
    }

    /// Every task gets all the servers of its workspace.
    func servers(for workspace: Workspace) -> [SSHConnection] {
        servers?.workspacePath == workspace.primaryPath ? servers?.connections ?? [] : []
    }

    func loadServers(workspacePath: String) async {
        var connections: [SSHConnection] = []
        if !workspacePath.isEmpty {
            // The reader that does not move an old file: the composer can be
            // reading, and moving, the same one.
            connections = await Task.detached(priority: .userInitiated) {
                SSHConnectionManager.loadForExport(workspacePath: workspacePath)
            }.value
        }
        guard !Task.isCancelled else { return }
        servers = (workspacePath, connections)
    }

    // MARK: - Usage

    func showContextPreview(of task: AgentTask) { contextPreviewTask = task.persistentModelID }

    /// True once for each request, and only for the page of that task.
    func takeContextPreviewRequest(of task: AgentTask) -> Bool {
        guard let wanted = contextPreviewTask, task.isLive, wanted == task.persistentModelID else { return false }
        contextPreviewTask = nil
        return true
    }

    // MARK: - On screen

    func pause() {
        isPaused = true
        checkouts.last?.git.pauseRefresh()
    }

    func resume() {
        isPaused = false
        checkouts.last?.git.resumeRefresh()
        checkWorktree()
    }

    func columnAppeared() { columnsOnScreen += 1 }

    /// Asked a moment later: when one column takes the place of another, the
    /// new one can come first or last.
    func columnDisappeared() {
        columnsOnScreen -= 1
        Task { if columnsOnScreen == 0 { rest() } }
    }

    /// Nothing is read while nobody looks. What is known stays, and so does
    /// what the person asked for.
    func rest() {
        pause()
        outputs.stop()
        newWork = nil
    }

    // MARK: - Deleted

    /// This outlives the column, so a task or a workspace can be deleted while
    /// another page is open, and nothing tells the models of git and Docker,
    /// which would ask it at the next answer.
    private func watchDeletions() {
        guard saveObserver == nil else { return }
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: .main
        ) { [weak self] notification in
            guard let deleted = TaskDetailsDeletion(notification) else { return }
            MainActor.assumeIsolated { self?.letGo(of: deleted) }
        }
    }

    private func letGo(of deleted: TaskDetailsDeletion) {
        let gone = checkouts.filter { deleted.contains($0.task) || deleted.contains($0.workspace) }
        if !gone.isEmpty {
            for checkout in gone { checkout.git.pauseRefresh() }
            checkouts.removeAll { checkout in gone.contains { $0.git === checkout.git } }
        }
        outputs.letGo(of: deleted)

        guard let owner = containerOwner else { return }
        let isWorkspaceGone = deleted.contains(owner.workspace)
        guard isWorkspaceGone || owner.task.map({ deleted.contains($0) }) == true else { return }
        containerTask = nil
        wantedContainerTask = nil
        imageTask = nil
        newWork = nil
        if isWorkspaceGone {
            // An image on its way would still be set on the workspace.
            docker.cancelImageRequest(for: owner.workspace)
            docker = makeDocker()
            containerOwner = nil
            containerFolders = nil
            servers = nil
        } else {
            docker.show(owner.workspace)
            containerOwner = (nil, owner.workspace)
        }
    }
}

/// The tasks and workspaces that a save deleted.
struct TaskDetailsDeletion: Sendable {
    private let identifiers: [PersistentIdentifier]

    /// Nil when it deleted none, as almost every save.
    init?(_ notification: Notification) {
        let value = notification.userInfo?[ModelContext.NotificationKey.deletedIdentifiers.rawValue]
        let all = value as? [PersistentIdentifier] ?? Array(value as? Set<PersistentIdentifier> ?? [])
        identifiers = all.filter { $0.entityName == "AgentTask" || $0.entityName == "Workspace" }
        if identifiers.isEmpty { return nil }
    }

    /// Compared one by one: equal identifiers can have different hashes.
    func contains(_ model: some PersistentModel) -> Bool {
        identifiers.contains(model.persistentModelID)
    }
}
