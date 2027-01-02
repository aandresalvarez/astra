import Foundation
import SwiftData
import ASTRACore
import ASTRAGitContracts
import ASTRAModels
import ASTRAPersistence

/// The rules of the column, without views.

/// The checkout the facts of Changes are about. Two tasks that work in the same
/// checkout share them; another checkout never shows them.
struct TaskDetailsCheckout: Equatable {
    let workspace: PersistentIdentifier
    let primaryPath: String
    let additionalPaths: [String]
    let activeWorkingPath: String?
    let executionRootPath: String?

    init(task: AgentTask, workspace: Workspace) {
        self.workspace = workspace.persistentModelID
        primaryPath = workspace.primaryPath
        additionalPaths = workspace.additionalPaths
        activeWorkingPath = workspace.activeWorkingPath
        executionRootPath = task.executionRootPath
    }
}

/// Where a changed file is on disk.
enum TaskDetailsFilePath {
    /// Git names a file from the top of its checkout, and a task can work in a
    /// folder inside it. Reads the disk.
    static func absolute(_ relativePath: String, workingPath: String) -> String {
        let folder = URL(fileURLWithPath: workingPath, isDirectory: true).standardizedFileURL.path
        var top = GitCheckoutLayout.worktreeRoot(containing: folder)
        if top != folder {
            // Git follows a linked folder to where it really is.
            let real = URL(fileURLWithPath: folder, isDirectory: true).resolvingSymlinksInPath().path
            if real != folder { top = GitCheckoutLayout.worktreeRoot(containing: real) }
        }
        return URL(fileURLWithPath: top ?? folder, isDirectory: true)
            .appendingPathComponent(relativePath).standardizedFileURL.path
    }

    @MainActor
    static func find(_ file: GitStatusFile, in git: WorkspaceGitViewModel) async -> (path: String, exists: Bool)? {
        guard let folder = git.workingPath else { return nil }
        let relativePath = file.relativePath
        return await Task.detached(priority: .userInitiated) {
            let path = absolute(relativePath, workingPath: folder)
            return (path, FileManager.default.fileExists(atPath: path))
        }.value
    }
}

/// The first rows of a list, until the person asks for all of them.
enum TaskDetailsShortList {
    static let outputLimit = 5
    static let attachmentLimit = 5
    static let changedFileLimit = 10
    static let serverLimit = 3
    static let remoteJobLimit = 5
    static let commentLimit = 5

    /// One row more is not worth a button that takes its place.
    static func visibleCount(of count: Int, limit: Int, showsAll: Bool) -> Int {
        showsAll || count <= limit + 1 ? count : limit
    }
}

// MARK: - Changes

/// What Changes says about the checkout of the task.
struct TaskDetailsChanges: Equatable {
    enum NextAction: Equatable {
        case commitAndPush
        case push
        case createPullRequest

        /// The first of what the repository offers now. The others follow from it.
        init?(offered: [String]) {
            switch offered.first {
            case WorkspaceRailSectionPresentation.commitAndPushAction?: self = .commitAndPush
            case WorkspaceRailSectionPresentation.pushAction?: self = .push
            case WorkspaceRailSectionPresentation.createPullRequestAction?: self = .createPullRequest
            default: return nil
            }
        }

        var title: String {
            switch self {
            case .commitAndPush: "Commit & push"
            case .push: "Push"
            case .createPullRequest: "Create pull request…"
            }
        }

        var symbolName: String {
            switch self {
            case .commitAndPush, .push: "arrow.up.circle"
            case .createPullRequest: "arrow.triangle.pull"
            }
        }
    }

    struct Sync: Equatable {
        var text: String
        /// The remote has commits this checkout does not, so a push is refused.
        var needsPull: Bool
    }

    var branch: String
    /// Only with more than one to choose from.
    var repositoryName: String?
    /// Only when it is not the main folder of the repository.
    var checkoutName: String?
    var changedFileCount: Int
    var nextAction: NextAction?

    /// Nil until the branch is known, so that a repository appears once and
    /// whole.
    init?(
        repositoryNames: [String], selectedRepositoryName: String?, branch: String,
        checkoutName: String?, changedFileCount: Int, offeredActions: [String]
    ) {
        let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selectedRepositoryName, !branch.isEmpty else { return nil }
        self.branch = branch == "unknown" ? "Unknown" : branch
        repositoryName = repositoryNames.count > 1 ? selectedRepositoryName : nil
        self.checkoutName = checkoutName
        self.changedFileCount = changedFileCount
        nextAction = NextAction(offered: offeredActions)
    }

    @MainActor
    init?(_ git: WorkspaceGitViewModel) {
        self.init(
            repositoryNames: git.repositories.map(\.name),
            selectedRepositoryName: git.selectedRepository?.name,
            branch: git.currentBranch,
            checkoutName: git.isUsingWorktree
                ? git.activeWorktree?.displayName ?? (git.activeWorkingPath as NSString?)?.lastPathComponent
                : nil,
            changedFileCount: Set(git.statusFiles.map(\.relativePath)).count,
            offeredActions: WorkspaceGitPanelPresentation.footerActions(for: git)
        )
    }

    /// A draft in the main folder says so, because it can still go elsewhere. So
    /// does every task of a repository that has worktrees.
    func checkoutText(hasWorktrees: Bool, canChoose: Bool) -> String? {
        checkoutName ?? (hasWorktrees || canChoose ? "Main folder" : nil)
    }

    var filesText: String { changedFileCount == 0 ? "None changed" : "\(changedFileCount) changed" }

    static func sync(ahead: Int, behind: Int, hasUpstream: Bool) -> Sync? {
        if ahead > 0, behind > 0 {
            return Sync(text: "\(ahead) ahead, \(behind) behind: pull first", needsPull: true)
        }
        if behind > 0 { return Sync(text: "\(behind) behind: pull first", needsPull: true) }
        guard ahead > 0 else { return nil }
        let commits = ahead == 1 ? "1 commit" : "\(ahead) commits"
        return Sync(text: "\(commits) to \(hasUpstream ? "push" : "publish")", needsPull: false)
    }

    static func pullRequestText(isDraft: Bool, checks: GitHubPullRequestCheckSummary?) -> String {
        let state = isDraft ? "Draft" : "Open"
        switch checks?.state {
        case .failing?: return "\(state) · \(checks?.failingCount ?? 0) failing"
        case .pending?: return "\(state) · \(checks?.pendingCount ?? 0) running"
        case .passing?: return "\(state) · passing"
        case .none?, nil: return state
        }
    }

    /// Nil when nothing went wrong. Without this, checks that did not load look
    /// the same as a pull request that has none.
    static func notLoadedText(_ what: String, issue: String?) -> String? {
        guard let issue = issue?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let text = "The \(what) of the pull request could not be loaded"
        return issue.isEmpty ? "\(text)." : "\(text): \(issue)"
    }

    static func commentsText(total: Int, new: Int) -> String {
        new > 0 ? "\(total) · \(new) new" : "\(total)"
    }
}

// MARK: - Runs in

/// Where the project commands of a task run.
enum TaskDetailsPlace: Equatable {
    case thisMac
    case container(String)

    init(_ environment: WorkspaceExecutionEnvironment) {
        self = environment.isContainerized ? .container(environment.displayName) : .thisMac
    }

    /// The place before the container rows are loaded, or when nothing defines
    /// a container. A task keeps the place it was made with. Only a draft without
    /// one follows its workspace, and one that ran before is the exception: the
    /// container rows, which come for every such draft, know it.
    @MainActor
    init(task: AgentTask, workspace: Workspace) {
        self.init(DockerExecutionPlanner.resolveEnvironment(from: .init(
            taskSnapshotJSON: task.executionEnvironmentSnapshotJSON,
            workspaceEnvironmentJSON: workspace.activeExecutionEnvironmentJSON,
            isDraft: task.status == .draft, hasRuns: false
        )))
    }

    var title: String {
        switch self {
        case .thisMac: "This Mac"
        case .container(let name): name
        }
    }

    /// Where new work of the workspace starts.
    init(newWorkIn workspace: Workspace) {
        self.init(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON))
    }

    static let runInContainer = "Run in a container…"

    /// An image the person names is for new work. Only a draft goes with it.
    static func imageScope(isDraft: Bool) -> String {
        isDraft
            ? "For this draft and for new tasks in this workspace."
            : "For new tasks in this workspace. This task stays where it is."
    }

    var symbolName: String {
        switch self {
        case .thisMac: "desktopcomputer"
        case .container: "shippingbox"
        }
    }

    /// The container row says "Container · Ready". Here the name is on the left,
    /// so only the state is left to say.
    static func state(value: String, selectedTitle: String) -> String {
        if value == selectedTitle { return "" }
        let prefix = selectedTitle + " · "
        return value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
    }
}

// MARK: - Routine

/// The routine behind a task.
struct TaskDetailsRoutine {
    let schedule: TaskSchedule
    /// False for a routine the person made from this task.
    let startsThisTask: Bool

    @MainActor
    init?(task: AgentTask, schedules: [TaskSchedule]) {
        let schedules = schedules.filter(\.isLive)
        if let origin = task.originScheduleID, let schedule = schedules.first(where: { $0.id == origin }) {
            self.schedule = schedule
            startsThisTask = true
        } else if let schedule = schedules.filter({ $0.sourceTaskID == task.id }).max(by: { $0.createdAt < $1.createdAt }) {
            self.schedule = schedule
            startsThisTask = schedule.resultMode == .sameThread
        } else {
            return nil
        }
    }

    /// The words that its page has for its times.
    @MainActor
    var detail: String {
        let when = RoutineWords().when(RoutineTiming(schedule))
        return schedule.isEnabled ? when : "\(when) · Off"
    }

    var help: String {
        startsThisTask ? "Open the routine that starts this task" : "Open the routine made from this task"
    }
}

// MARK: - Attached

/// A file or a folder that the person gave to the task.
struct TaskDetailsAttachment: Equatable, Identifiable, Sendable {
    /// As the task or the message keeps it.
    let path: String
    /// Where it is on disk.
    let filePath: String
    let name: String
    let isFolder: Bool
    let isMissing: Bool
    /// The task keeps it for each next message, so the person can take it away.
    /// What came with one message is a part of that message.
    let isInput: Bool

    var id: String { path }

    /// The composer of a draft has these files as its own list and saves that
    /// list, so what is taken away here would come back with the next message.
    func canBeRemoved(isDraft: Bool, isArchived: Bool) -> Bool { isInput && !isDraft && !isArchived }

    var symbolName: String { isMissing ? "exclamationmark.triangle" : isFolder ? "folder" : "paperclip" }

    var help: String {
        isMissing ? "\(filePath)\n\nMissing: macOS may have removed it from a temporary folder." : filePath
    }

    /// First those of the task and then those of its messages, each once. A
    /// missing one stays, so that it can be taken away. Reads the disk.
    static func list(
        inputs: [String], messagePaths: [String], fileManager: FileManager = .default
    ) -> [TaskDetailsAttachment] {
        var seen: Set<String> = []
        let given = ComposerAttachments.paths(in: inputs).map { (path: $0, isInput: true) }
            + messagePaths.map { (path: $0, isInput: false) }
        let found = given.compactMap { item -> (path: String, filePath: String, isInput: Bool)? in
            let filePath = TaskFileIndex.normalizedPath(item.path)
            return seen.insert(filePath).inserted ? (item.path, filePath, item.isInput) : nil
        }
        let repeated = WorkspaceRailSectionPresentation.duplicateBasenames(found.map(\.filePath))
        return found.map { item in
            var isFolder = ObjCBool(false)
            let exists = fileManager.fileExists(atPath: item.filePath, isDirectory: &isFolder)
            return TaskDetailsAttachment(
                path: item.path, filePath: item.filePath,
                name: WorkspaceRailSectionPresentation.outputDisplayName(item.filePath, duplicateBasenames: repeated),
                isFolder: isFolder.boolValue, isMissing: !exists, isInput: item.isInput
            )
        }
    }
}

// MARK: - Usage

/// What the task has used. Nothing says how much a model can take: ASTRA does
/// not know that number.
struct TaskDetailsUsage: Equatable {
    struct LastRun: Equatable, Sendable {
        var startedAt: Date
        /// Nil while it runs.
        var completedAt: Date?
        /// What the agent read, the conversation so far among it.
        var inputTokens: Int
    }

    struct Row: Equatable, Identifiable {
        let symbolName: String
        let title: String
        let value: String
        let help: String
        /// The row shows what the next message sends.
        var opensPreview = false

        var id: String { title }
    }

    var tokens = 0
    /// Zero for no limit.
    var tokenBudget = 0
    var costUSD = 0.0
    var lastRun: LastRun?

    /// Only what there is to say. The way to the preview does not depend on a
    /// number, so a task that has not run yet has it too.
    func rows(offersPreview: Bool) -> [Row] {
        var rows: [Row] = []
        let context = lastRun?.inputTokens ?? 0
        if context > 0 || offersPreview {
            let help = [
                context > 0 ? "Tokens that the last run read" : nil,
                offersPreview ? "See what the next message sends" : nil
            ]
            rows.append(Row(
                symbolName: "circle.dashed", title: "Context",
                value: context > 0 ? Formatters.formatTokens(context) : "",
                help: help.compactMap { $0 }.joined(separator: "\n"),
                opensPreview: offersPreview
            ))
        }
        if tokens > 0 {
            rows.append(Row(
                symbolName: "number", title: "Tokens", value: Formatters.formatTokens(tokens),
                help: "Tokens that this task has used"
            ))
        }
        if tokenBudget > 0 {
            rows.append(Row(
                symbolName: "speedometer", title: "Budget", value: Formatters.formatTokens(tokenBudget),
                help: "Tokens that this task can use"
            ))
        }
        if costUSD > 0 {
            rows.append(Row(
                symbolName: "dollarsign.circle", title: "Cost",
                value: costUSD < 0.01 ? "< $0.01" : String(format: "$%.2f", costUSD),
                help: "What the provider reported for this task"
            ))
        }
        if let lastRun, let completedAt = lastRun.completedAt {
            rows.append(Row(
                symbolName: "clock", title: "Last run",
                value: Self.duration(Int(completedAt.timeIntervalSince(lastRun.startedAt))),
                help: "How long the last run took"
            ))
        }
        return rows
    }

    static func duration(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3_600)h \(seconds % 3_600 / 60)m"
    }
}
