import Foundation
import SwiftData
import ASTRAGitContracts
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// A workspace with tasks in memory, for the tests of the details column.
@MainActor
struct TaskDetailsFixture {
    let container: ModelContainer
    let workspace: Workspace

    var context: ModelContext { container.mainContext }

    /// The models of git and Docker still ask for a task after a test ends, and
    /// a task whose container is gone stops the whole run.
    private static var retained: [ModelContainer] = []

    init(primaryPath: String = "/tmp/astra-task-details/site") throws {
        container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        Self.retained.append(container)
        workspace = Workspace(name: "Site", primaryPath: primaryPath)
        container.mainContext.autosaveEnabled = false
        container.mainContext.insert(workspace)
        try container.mainContext.save()
    }

    func task(_ title: String, checkout: String? = nil) throws -> AgentTask {
        let task = AgentTask(title: title, goal: title, workspace: workspace)
        task.executionRootPath = checkout
        context.insert(task)
        try context.save()
        return task
    }

    /// Lets the main actor go on until `condition` holds. It counts turns, not
    /// time, so a busy machine only makes it slower.
    static func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

/// Repositories without git. The branch depends on the folder that is asked.
final class TaskDetailsGitFake: GitRepositoryOperating, @unchecked Sendable {
    let repositories: [GitRepositoryInfo]
    let branch: @Sendable (String) -> String
    var statusFiles: [GitStatusFile] = []
    var pullRequest: GitHubPullRequestRef?
    var checks: GitHubPullRequestCheckSummary?
    var comments: GitHubPullRequestCommentSummary?
    var remote = false
    var branchLog = ""
    var worktrees: [GitWorktreeInfo] = []
    var diffStats = (additions: 0, deletions: 0)

    init(repositories: [GitRepositoryInfo], branch: @escaping @Sendable (String) -> String) {
        self.repositories = repositories
        self.branch = branch
    }

    func acquireIndexGuard() -> Bool { true }
    func releaseIndexGuard() {}
    func scanForGitRepositories(primaryPath: String, additionalPaths: [String]) async -> [GitRepositoryInfo] { repositories }
    func getCurrentBranch(at repoPath: String) async -> String { branch(repoPath) }
    func getLocalBranches(at repoPath: String) async -> [String] { [branch(repoPath)] }
    func checkoutBranch(_ branch: String, at repoPath: String) async throws {}
    func createBranch(_ branch: String, from base: String?, at repoPath: String) async throws {}
    func getStatusFiles(at repoPath: String) async -> [GitStatusFile] { statusFiles }
    func stageFile(_ file: GitStatusFile, at repoPath: String) async throws {}
    func stageAll(at repoPath: String) async throws {}
    func unstageFile(_ file: GitStatusFile, at repoPath: String) async throws {}
    func unstageAll(at repoPath: String) async throws {}
    func applyDiffPatchToIndex(_ patch: String, at repoPath: String, reverse: Bool) async throws {}
    func commit(message: String, at repoPath: String) async throws {}
    func pullRebase(at repoPath: String) async throws {}
    func push(at repoPath: String) async throws {}
    func pushSetUpstream(branch: String, remote: String, at repoPath: String) async throws {}
    func hasRemote(at repoPath: String) async -> Bool { remote }
    func lookupOpenPullRequest(repoPath: String, head: String, ghPathOverride: String?) async -> GitHubPullRequestLookupResult {
        pullRequest.map { .found($0) } ?? .none
    }
    func lookupPullRequestComments(
        repoPath: String, pullRequest: GitHubPullRequestRef, ghPathOverride: String?
    ) async -> GitHubPullRequestCommentLookupResult {
        comments.map { .found($0) } ?? .unavailable("No comments in this test.")
    }
    func lookupPullRequestChecks(
        repoPath: String, pullRequest: GitHubPullRequestRef, ghPathOverride: String?
    ) async -> GitHubPullRequestCheckLookupResult {
        checks.map { .found($0) } ?? .unavailable("No checks in this test.")
    }
    func getUnpushedCommitCount(at repoPath: String) async -> Int { 0 }
    func getAheadBehind(at repoPath: String) async -> (ahead: Int, behind: Int)? { nil }
    func hasUpstream(at repoPath: String) async -> Bool { remote }
    func getDefaultRemote(at repoPath: String) async -> String? { nil }
    func getStagedDiff(at repoPath: String, limit: Int) async -> String { "" }
    func getFileDiff(at repoPath: String, file: GitStatusFile, limit: Int) async -> GitFileDiff {
        GitFileDiff(id: file.id, file: file, kind: .unavailable, diff: "", isTruncated: false, message: nil)
    }
    func getRecentCommitSubjects(at repoPath: String, count: Int) async -> [String] { [] }
    func getDefaultBaseBranch(at repoPath: String, remote: String?) async -> String { "origin/main" }
    func getBranchLog(at repoPath: String, base: String, branch: String, limit: Int, maxBytes: Int) async -> String { branchLog }
    func getBranchDiffStat(at repoPath: String, base: String, branch: String, maxBytes: Int) async -> String { "" }
    func getDiffStats(at repoPath: String) async -> (additions: Int, deletions: Int) { diffStats }
    func listWorktrees(at repoPath: String) async -> [GitWorktreeInfo] { worktrees }
    func localBranchExists(_ branch: String, at repoPath: String) async -> Bool { false }
    func addWorktree(
        repoPath: String, branch: String, createBranch: Bool, base: String?, worktreesRoot: String
    ) async throws -> String { repoPath }
    func removeWorktree(repoPath: String, worktreePath: String, force: Bool) async throws {}
    func getRemoteURL(at repoPath: String, remote: String?) async -> String? { nil }
    func createPullRequest(
        repoPath: String, base: String, head: String, title: String, body: String, ghPathOverride: String?
    ) async throws -> String { "https://example.org/site/pull/1" }
    func normalizeBaseBranch(_ raw: String) -> String { raw }
}
