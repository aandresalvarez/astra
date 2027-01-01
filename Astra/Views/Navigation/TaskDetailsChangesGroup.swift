import AppKit
import SwiftData
import SwiftUI
import ASTRAGitContracts
import ASTRAModels

/// The repository the open task works in: branch, changed files, pull request,
/// and the one thing to do next. The actions and their sheets are those of the
/// old details panel, with the same model.
///
/// In an archived workspace it says how the task left the repository, and
/// changes nothing there.
struct TaskDetailsChangesGroup: View {
    @ObservedObject var git: WorkspaceGitViewModel
    /// Why the worktree of this task cannot be used.
    let unavailable: String?
    let relay: TaskDetailsRelay

    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isWorkspaceArchived) private var isArchived
    @State private var isChoosingRepository = false
    @State private var isChoosingCheckout = false
    @State private var isCommitting = false
    @State private var showsFiles = false
    @State private var showsAllFiles = false
    @State private var showsComments = false

    var body: some View {
        if let changes = TaskDetailsChanges(git) {
            TaskDetailsGroup(title: "Changes") {
                repositoryRow(changes)
                branchRow(changes)
                checkoutRow(changes)
                filesRow(changes)
                if showsFiles, changes.changedFileCount > 0 { fileList }
                if let pullRequest = git.openPullRequest { pullRequestRow(pullRequest) }
                if let comments = git.pullRequestComments, comments.hasComments { commentsRow(comments) }
                notes(changes)
                if let action = changes.nextAction, !isArchived { actionButton(action) }
            }
            .modifier(TaskDetailsChangesSheets(git: git, isCommitting: $isCommitting, openFile: open))
        }
    }

    // MARK: - Where it works

    @ViewBuilder
    private func repositoryRow(_ changes: TaskDetailsChanges) -> some View {
        if let name = changes.repositoryName, isArchived {
            TaskDetailsRow(symbolName: "folder", title: "Repository", value: name)
                .help(git.selectedRepositoryFullPath ?? name)
        } else if let name = changes.repositoryName {
            Button { isChoosingRepository = true } label: {
                TaskDetailsRow(symbolName: "folder", title: "Repository", value: name)
            }
            .buttonStyle(TaskDetailsRowButtonStyle())
            .popover(isPresented: $isChoosingRepository, arrowEdge: .leading) {
                RepositoryPickerPopoverView(viewModel: git) { isChoosingRepository = false }
            }
            .help(git.selectedRepositoryFullPath ?? name)
        }
    }

    @ViewBuilder
    private func branchRow(_ changes: TaskDetailsChanges) -> some View {
        let row = TaskDetailsRow(symbolName: "arrow.triangle.branch", title: "Branch", value: changes.branch)
        if isArchived {
            row.help(changes.branch)
        } else {
            Button { git.showBranchPickerPopover = true } label: { row }
                .buttonStyle(TaskDetailsRowButtonStyle())
                .popover(isPresented: $git.showBranchPickerPopover, arrowEdge: .leading) {
                    BranchPickerPopoverView(viewModel: git)
                }
                .help("\(changes.branch): switch branch")
        }
    }

    /// A task that ran keeps its checkout, so for it this is only a fact.
    @ViewBuilder
    private func checkoutRow(_ changes: TaskDetailsChanges) -> some View {
        if let name = changes.checkoutName, isArchived {
            TaskDetailsRow(symbolName: "square.split.2x1", title: "Worktree", value: name)
                .help(git.activeWorkingPath ?? name)
        } else if let name = changes.checkoutName {
            Button { isChoosingCheckout = true } label: {
                TaskDetailsRow(symbolName: "square.split.2x1", title: "Worktree", value: name)
            }
            .buttonStyle(TaskDetailsRowButtonStyle())
            .popover(isPresented: $isChoosingCheckout, arrowEdge: .leading) {
                WorktreeLocationPopoverView(viewModel: git) { isChoosingCheckout = false }
            }
            .help(git.activeWorkingPath ?? name)
        }
    }

    // MARK: - Files

    @ViewBuilder
    private func filesRow(_ changes: TaskDetailsChanges) -> some View {
        if changes.changedFileCount == 0 {
            TaskDetailsRow(symbolName: "plus.forwardslash.minus", title: "Files", value: changes.filesText)
        } else {
            Button {
                withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { showsFiles.toggle() }
            } label: {
                TaskDetailsRow(
                    symbolName: "plus.forwardslash.minus", title: "Files", value: changes.filesText,
                    accessory: .disclosure(isExpanded: showsFiles)
                )
            }
            .buttonStyle(TaskDetailsRowButtonStyle())
            .contextMenu {
                if !isArchived {
                    Button("Stage All") { git.stageAll() }
                    Button("Unstage All") { git.unstageAll() }
                }
            }
            .help("\(showsFiles ? "Hide" : "Show") the changed files (+\(git.additions) −\(git.deletions) lines)")
        }
    }

    @ViewBuilder
    private var fileList: some View {
        let files = git.statusFiles
        let count = TaskDetailsShortList.visibleCount(
            of: files.count, limit: TaskDetailsShortList.changedFileLimit, showsAll: showsAllFiles
        )
        if git.hasConflicts {
            TaskDetailsNote(text: "Resolve the conflicts before you create a pull request.", color: Stanford.statusError)
                .padding(.leading, TaskDetailsLayout.textInset)
                .padding(.vertical, 4)
        }
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(files.prefix(count)) { file in
                TaskDetailsChangedFileRow(file: file, git: git) { open(file) }
            }
        }
        if count < files.count {
            TaskDetailsShowAllButton(count: files.count) { showsAllFiles = true }
        }
    }

    /// A file that is not there any more has only its changes to show.
    private func open(_ file: GitStatusFile) {
        guard !file.isDeleted else { return git.loadDiff(for: file) }
        let git = git, relay = relay
        Task {
            if let found = await TaskDetailsFilePath.find(file, in: git), found.exists {
                relay.actions.openChangedFile(found.path)
            } else {
                git.loadDiff(for: file)
            }
        }
    }

    // MARK: - Pull request

    private func pullRequestRow(_ pullRequest: GitHubPullRequestRef) -> some View {
        let text = TaskDetailsChanges.pullRequestText(isDraft: pullRequest.isDraft, checks: git.pullRequestChecks)
        let isFailing = git.pullRequestChecks?.state == .failing
        return Button { git.openExistingPullRequest() } label: {
            TaskDetailsRow(
                symbolName: "arrow.triangle.pull", title: "Pull request", value: text,
                valueColor: isFailing ? Stanford.statusError : Stanford.interactive
            )
        }
        .buttonStyle(TaskDetailsRowButtonStyle())
        .contextMenu {
            Button("Copy Link") { git.copyPullRequestURL() }
        }
        .help("Open #\(pullRequest.number)\(pullRequest.title.isEmpty ? "" : ": \(pullRequest.title)") in the browser")
    }

    @ViewBuilder
    private func commentsRow(_ comments: GitHubPullRequestCommentSummary) -> some View {
        let new = git.newPullRequestCommentCount
        Button {
            withAnimation(AstraMotion.disclosure(reduceMotion: reduceMotion)) { showsComments.toggle() }
        } label: {
            TaskDetailsRow(
                symbolName: "text.bubble", title: "Comments",
                value: TaskDetailsChanges.commentsText(total: comments.totalCommentCount, new: new),
                accessory: .disclosure(isExpanded: showsComments)
            )
        }
        .buttonStyle(TaskDetailsRowButtonStyle())
        .help(showsComments ? "Hide the comments" : "Show the comments of the pull request")
        if showsComments {
            TaskDetailsComments(comments: comments.comments, hasNew: new > 0) {
                answerComments()
            } markRead: {
                git.markPullRequestCommentsSeen()
            } openAll: {
                git.openExistingPullRequest()
            }
        }
    }

    private func answerComments() {
        guard let task = git.createPullRequestCommentTask(modelContext: modelContext) else { return }
        relay.actions.showTaskCreated(task)
    }

    // MARK: - What is in the way, and what is next

    @ViewBuilder
    private func notes(_ changes: TaskDetailsChanges) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let unavailable { TaskDetailsNote(text: unavailable, lineLimit: 8) }
            if let error = git.errorMessage {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TaskDetailsNote(text: error, color: Stanford.statusError)
                    Button { git.errorMessage = nil } label: {
                        Image(systemName: "xmark")
                            .font(Stanford.ui(10, weight: .semibold))
                            .foregroundStyle(Stanford.textTertiary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss the message")
                }
            }
            if let sync = TaskDetailsChanges.sync(
                ahead: git.pushableCommitCount, behind: git.behind, hasUpstream: git.hasUpstream
            ) {
                TaskDetailsNote(text: sync.text, color: sync.needsPull ? Stanford.statusInfo : Stanford.textSecondary)
            }
            // Only where it matters: a pull request may exist that is not shown.
            if git.openPullRequest == nil, let notice = git.pullRequestLookupNotice,
               git.pullRequestLookupAuthBlocked || changes.nextAction == .createPullRequest {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    TaskDetailsNote(text: notice.caption).help(notice.help)
                    if git.pullRequestLookupAuthBlocked {
                        TaskDetailsVerb("Retry") { git.retryPullRequestLookup() }
                    }
                }
            }
        }
        .padding(.leading, TaskDetailsLayout.textInset)
    }

    private func actionButton(_ action: TaskDetailsChanges.NextAction) -> some View {
        let isWorking = action == .createPullRequest ? git.isSuggestingPR : git.isSyncing
        let isPossible = unavailable == nil && (action == .createPullRequest || git.hasChanges || git.canPush)
        return TaskDetailsActionButton(
            title: isWorking && action == .createPullRequest ? "Writing a draft…" : action.title,
            symbolName: action.symbolName, isWorking: isWorking
        ) {
            switch action {
            case .commitAndPush, .push: isCommitting = true
            case .createPullRequest: Task { await git.suggestPullRequest() }
            }
        }
        .disabled(isWorking || !isPossible)
        .contextMenu {
            if action == .createPullRequest {
                Button("Open GitHub Without a Draft") { git.openPullRequestURL(with: nil) }
            }
        }
        .help(unavailable ?? help(for: action))
        .padding(.top, 6)
    }

    private func help(for action: TaskDetailsChanges.NextAction) -> String {
        switch action {
        case .commitAndPush: "Commit the changed files, and push them"
        case .push: git.hasRemote ? "Push the commits of this branch" : "Add a remote before you push"
        case .createPullRequest: "Write a draft of the pull request, to check before it is created"
        }
    }
}

struct TaskDetailsChangedFileRow: View {
    let file: GitStatusFile
    let git: WorkspaceGitViewModel
    let open: () -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Text(file.displayPath)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 0)
                Text(file.status)
                    .font(Stanford.ui(11, weight: .semibold))
                    .foregroundStyle(file.isConflict ? Stanford.statusError : Stanford.textTertiary)
                    .accessibilityLabel(Self.statusText(file))
            }
            .font(Stanford.ui(13))
            .padding(.leading, TaskDetailsLayout.textInset)
            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(TaskDetailsRowButtonStyle())
        .help("\(file.displayPath)\n\(Self.statusText(file))")
        .contextMenu {
            Button("View Changes") { git.loadDiff(for: file) }
            if !isArchived {
                Button(file.isStaged ? "Unstage" : "Stage") {
                    if file.isStaged { git.unstage(file: file) } else { git.stage(file: file) }
                }
            }
            Divider()
            Button("Copy Path") {
                withPath { path in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                }
            }
            Button("Reveal in Finder") {
                withPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) }
            }
        }
    }

    private func withPath(_ use: @escaping @MainActor (String) -> Void) {
        Task {
            if let found = await TaskDetailsFilePath.find(file, in: git) { use(found.path) }
        }
    }

    static func statusText(_ file: GitStatusFile) -> String {
        let change = if file.isConflict { "Conflict" }
        else if file.isUntracked || file.status == "A" { "New" }
        else if file.isDeleted { "Deleted" }
        else if file.isRenamed { "Renamed" }
        else if file.isCopied { "Copied" }
        else { "Changed" }
        return file.isStaged ? "\(change), staged" : change
    }
}

/// The newest comments of the pull request, under their row.
struct TaskDetailsComments: View {
    let comments: [GitHubPullRequestComment]
    let hasNew: Bool
    let answer: () -> Void
    let markRead: () -> Void
    let openAll: () -> Void
    @Environment(\.isWorkspaceArchived) private var isArchived

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(comments.prefix(TaskDetailsShortList.commentLimit)) { comment in
                VStack(alignment: .leading, spacing: 2) {
                    Text(comment.preview)
                        .font(Stanford.ui(12))
                        .lineLimit(3)
                    Text("\(comment.author) · \(comment.locationLabel)")
                        .font(Stanford.ui(11))
                        .foregroundStyle(Stanford.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .fixedSize(horizontal: false, vertical: true)
                .help(comment.locationLabel)
            }
            if !isArchived {
                HStack(spacing: 14) {
                    TaskDetailsVerb("Answer in a new task", action: answer)
                        .help("Start a task that addresses these comments")
                    if hasNew { TaskDetailsVerb("Mark read", action: markRead) }
                }
            }
            if comments.count > TaskDetailsShortList.commentLimit {
                TaskDetailsVerb("All \(comments.count) on GitHub", action: openAll)
            }
        }
        .padding(.leading, TaskDetailsLayout.textInset)
        .padding(.vertical, 6)
    }
}

/// The sheets of the repository, the same ones as in the old details panel.
private struct TaskDetailsChangesSheets: ViewModifier {
    @ObservedObject var git: WorkspaceGitViewModel
    @Binding var isCommitting: Bool
    let openFile: (GitStatusFile) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(item: pullRequestDraft) { draft in
                PRDraftSheet(
                    draft: draft.suggestion,
                    onCreate: { edited in
                        git.createPullRequest(with: edited, context: draft.context)
                        git.dismissPRDraft(id: draft.id)
                    },
                    onOpenInBrowser: { edited in
                        git.openPullRequestURL(with: edited, context: draft.context)
                        git.dismissPRDraft(id: draft.id)
                    },
                    onCancel: { git.dismissPRDraft(id: draft.id) }
                )
            }
            .sheet(isPresented: $isCommitting) {
                CommitSheet(viewModel: git, onDismiss: { isCommitting = false })
            }
            .sheet(item: $git.selectedFileDiff, onDismiss: { git.clearSelectedFileDiff() }) { diff in
                ChangedFileDiffSheet(
                    diff: diff,
                    isLoading: git.isLoadingFileDiff,
                    onOpenFile: { openFile(diff.file) },
                    onCopyDiff: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(diff.diff, forType: .string)
                    },
                    onApplyHunk: { git.applyDiffHunk($0, from: diff) },
                    onStageToggle: {
                        if diff.file.isStaged { git.unstage(file: diff.file) } else { git.stage(file: diff.file) }
                        git.clearSelectedFileDiff()
                    },
                    onDismiss: { git.clearSelectedFileDiff() }
                )
            }
            .sheet(isPresented: $git.isManagingWorktrees) { WorktreeSheet(viewModel: git) }
    }

    /// The model keeps a finished draft, so it also shows when the person comes
    /// back to the task that asked for it.
    private var pullRequestDraft: Binding<WorkspaceGitViewModel.PullRequestDraft?> {
        let id = git.presentablePRDraft?.id
        return Binding(get: { git.presentablePRDraft }, set: { value in
            if value == nil, let id { git.dismissPRDraft(id: id) }
        })
    }
}
