import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAGitContracts
import ASTRAModels
@testable import ASTRA

@Suite("Task details: what each group says")
@MainActor
struct TaskDetailsFactsTests {
    private typealias Rail = WorkspaceRailSectionPresentation

    @Test("The groups come in the order of the column")
    func groupOrder() {
        #expect(TaskDetailsGroupKind.allCases == [
            .changes, .outputs, .attached, .remoteJobs, .runsIn, .routine, .usage
        ])
    }

    // MARK: - Changes

    private func changes(
        repositories: [String] = ["site"], selected: String? = "site", branch: String = "main",
        checkout: String? = nil, files: Int = 0, offered: [String] = []
    ) -> TaskDetailsChanges? {
        TaskDetailsChanges(
            repositoryNames: repositories, selectedRepositoryName: selected, branch: branch,
            checkoutName: checkout, changedFileCount: files, offeredActions: offered
        )
    }

    @Test("The main folder is named where there is something else to choose or to tell it from")
    func checkout() throws {
        let inMain = try #require(changes())
        #expect(inMain.checkoutText(hasWorktrees: false, canChoose: false) == nil)
        #expect(inMain.checkoutText(hasWorktrees: true, canChoose: false) == "Main folder")
        #expect(inMain.checkoutText(hasWorktrees: false, canChoose: true) == "Main folder")
        let inWorktree = try #require(changes(checkout: "fix-login"))
        #expect(inWorktree.checkoutText(hasWorktrees: true, canChoose: false) == "fix-login")
    }

    @Test("Without a repository, or before its branch is known, there is no Changes group")
    func changesNeedARepository() {
        #expect(changes(repositories: [], selected: nil) == nil)
        #expect(changes(branch: "") == nil)
        #expect(changes(branch: "  ") == nil)
        #expect(changes(branch: "main")?.branch == "main")
        #expect(changes(branch: "unknown")?.branch == "Unknown")
    }

    @Test("The repository is a row only with more than one, the worktree only when it is used")
    func changesOptionalRows() {
        #expect(changes()?.repositoryName == nil)
        #expect(changes(repositories: ["site", "docs"])?.repositoryName == "site")
        #expect(changes()?.checkoutName == nil)
        #expect(changes(checkout: "site-menu")?.checkoutName == "site-menu")
        #expect(changes()?.filesText == "None changed")
        #expect(changes(files: 1)?.filesText == "1 changed")
    }

    private func nextAction(
        branch: String? = "topic", files: Int = 0, ahead: Int = 0, canStart: Bool = false, pullRequest: String? = nil
    ) -> TaskDetailsChanges.NextAction? {
        TaskDetailsChanges.NextAction(offered: Rail.footerActions(.init(
            branch: branch, changedFileCount: files, aheadCount: ahead,
            canStartPullRequest: canStart, openPullRequestLabel: pullRequest
        )))
    }

    @Test("Changes offers one action: commit, then push, then the pull request")
    func oneNextAction() {
        #expect(nextAction(files: 2, ahead: 1) == .commitAndPush)
        #expect(nextAction(files: 2, pullRequest: "#4") == .commitAndPush)
        #expect(nextAction(ahead: 1) == .push)
        #expect(nextAction(canStart: true) == .createPullRequest)
        #expect(nextAction(canStart: true, pullRequest: "#4") == nil)
        #expect(nextAction() == nil)
        #expect(nextAction(branch: nil, files: 2) == nil)
    }

    @Test("A checkout that is behind says to pull first")
    func syncText() {
        #expect(TaskDetailsChanges.sync(ahead: 0, behind: 0, hasUpstream: true) == nil)
        #expect(TaskDetailsChanges.sync(ahead: 1, behind: 0, hasUpstream: true)
            == .init(text: "1 commit to push", needsPull: false))
        #expect(TaskDetailsChanges.sync(ahead: 2, behind: 0, hasUpstream: false)
            == .init(text: "2 commits to publish", needsPull: false))
        #expect(TaskDetailsChanges.sync(ahead: 0, behind: 3, hasUpstream: true)?.needsPull == true)
        #expect(TaskDetailsChanges.sync(ahead: 1, behind: 3, hasUpstream: true)
            == .init(text: "1 ahead, 3 behind: pull first", needsPull: true))
    }

    @Test("The pull request says its state, and its checks when there are any")
    func pullRequestText() {
        func checks(passing: Int = 0, pending: Int = 0, failing: Int = 0) -> GitHubPullRequestCheckSummary {
            .init(
                totalCount: passing + pending + failing, passingCount: passing, pendingCount: pending,
                failingCount: failing, fetchedAt: .distantPast
            )
        }
        #expect(TaskDetailsChanges.pullRequestText(isDraft: true, checks: nil) == "Draft")
        #expect(TaskDetailsChanges.pullRequestText(isDraft: false, checks: checks()) == "Open")
        #expect(TaskDetailsChanges.pullRequestText(isDraft: false, checks: checks(passing: 3)) == "Open · passing")
        #expect(TaskDetailsChanges.pullRequestText(isDraft: true, checks: checks(passing: 3, pending: 2)) == "Draft · 2 running")
        #expect(TaskDetailsChanges.pullRequestText(isDraft: true, checks: checks(pending: 2, failing: 1)) == "Draft · 1 failing")
        #expect(TaskDetailsChanges.commentsText(total: 3, new: 0) == "3")
        #expect(TaskDetailsChanges.commentsText(total: 3, new: 1) == "3 · 1 new")
    }

    @Test("Checks or comments that could not be loaded say so, with the reason")
    func notLoaded() {
        #expect(TaskDetailsChanges.notLoadedText("checks", issue: nil) == nil)
        #expect(TaskDetailsChanges.notLoadedText("checks", issue: " ") == "The checks of the pull request could not be loaded.")
        #expect(TaskDetailsChanges.notLoadedText("comments", issue: "No connection.\n")
            == "The comments of the pull request could not be loaded: No connection.")
    }

    @Test("A changed file says what happened to it")
    func fileStatus() {
        func text(_ status: String, staged: Bool = false) -> String {
            TaskDetailsChangedFileRow.statusText(GitStatusFile(relativePath: "a.txt", status: status, isStaged: staged))
        }
        #expect(text("M") == "Changed")
        #expect(text("M", staged: true) == "Changed, staged")
        #expect(text("?") == "New")
        #expect(text("D") == "Deleted")
        #expect(text("U") == "Conflict")
    }

    @Test("A file is found from the top of its checkout, also when the task works in a folder inside it")
    func changedFilePath() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory
            .appendingPathComponent("astra-task-details-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        defer { try? files.removeItem(at: root) }
        func folder(_ name: String) throws -> String {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        }
        func path(_ workingPath: String) -> String {
            TaskDetailsFilePath.absolute("web/menu/Item.swift", workingPath: workingPath)
        }
        let site = try folder("site")
        _ = try folder("site/.git")
        #expect(path(site) == site + "/web/menu/Item.swift")
        #expect(path(try folder("site/web/menu")) == site + "/web/menu/Item.swift")

        // The top of a worktree inside the repository is the worktree, not the
        // repository around it. Its `.git` is a file.
        let worktree = try folder("site/worktrees/menu")
        try Data("gitdir: /nowhere".utf8).write(to: URL(fileURLWithPath: worktree + "/.git"))
        #expect(path(try folder("site/worktrees/menu/web")) == worktree + "/web/menu/Item.swift")

        // A link in one repository to a folder of another one.
        let docs = try folder("docs")
        _ = try folder("docs/.git")
        try files.createSymbolicLink(atPath: site + "/linked", withDestinationPath: try folder("docs/web"))
        #expect(URL(fileURLWithPath: path(site + "/linked")).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: docs + "/web/menu/Item.swift").resolvingSymlinksInPath().path)
    }

    // MARK: - Lists

    @Test("A list never hides a single row behind its button")
    func shortList() {
        func visible(_ count: Int, all: Bool = false) -> Int {
            TaskDetailsShortList.visibleCount(of: count, limit: 5, showsAll: all)
        }
        #expect(visible(0) == 0)
        #expect(visible(5) == 5)
        #expect(visible(6) == 6)
        #expect(visible(7) == 5)
        #expect(visible(7, all: true) == 7)
    }

    @Test("Outputs keep their order, newest first, and tell equal names apart")
    func outputRows() {
        let facts = Rail.OutputFacts(files: [
            .init(path: "/w/out/b/report.html", destination: .browser),
            .init(path: "/w/out/a/report.html", destination: .browser),
            .init(path: "/w/out/notes.md", destination: .files),
            .init(path: "/w/out/1.csv", destination: .query),
            .init(path: "/w/out/2.csv", destination: .query),
            .init(path: "/w/out/3.csv", destination: .query),
            .init(path: "/w/out/4.csv", destination: .query)
        ])

        let few = TaskDetailsOutputList.rows(facts, showsAll: false)
        #expect(few.map(\.name) == ["b/report.html", "a/report.html", "notes.md", "1.csv", "2.csv"])
        #expect(few.first?.symbolName == "globe")
        #expect(few.first?.path == "/w/out/b/report.html")
        #expect(TaskDetailsOutputList.rows(facts, showsAll: true).count == 7)
    }

    @Test("A job that can still change is always listed, in the order of the journal")
    func remoteJobRows() {
        func jobs(open: Set<Int>, of count: Int) -> [Rail.RemoteJob] {
            (0..<count).map { .init(id: "\($0)", label: "Job \($0)", status: "", isSettled: !open.contains($0)) }
        }
        func ids(_ jobs: [Rail.RemoteJob], all: Bool = false) -> [String] {
            TaskDetailsRemoteJobList.visible(jobs, showsAll: all).map(\.id)
        }
        #expect(ids(jobs(open: [], of: 6)).count == 6)
        #expect(ids(jobs(open: [0], of: 9)) == ["0", "5", "6", "7", "8"])
        #expect(ids(jobs(open: [0, 1, 2, 3, 4, 5], of: 9)) == ["0", "1", "2", "3", "4", "5"])
        #expect(ids(jobs(open: [0], of: 9), all: true).count == 9)
    }

    // MARK: - Usage

    @Test("An attachment is taken away only where nothing else would put it back")
    func removingAnAttachment() throws {
        let attached = TaskDetailsAttachment.list(inputs: ["/tmp/brief.pdf"], messagePaths: ["/tmp/photo.png"])
        let input = try #require(attached.first { $0.isInput })
        let sent = try #require(attached.first { !$0.isInput })
        #expect(input.canBeRemoved(isDraft: false, isArchived: false))
        // The composer of a draft saves its own list of these files.
        #expect(!input.canBeRemoved(isDraft: true, isArchived: false))
        #expect(!input.canBeRemoved(isDraft: false, isArchived: true))
        // What came with a message is a part of it.
        #expect(!sent.canBeRemoved(isDraft: false, isArchived: false))
    }

    @Test("Usage says what the task used, and never how much a model can take")
    func usage() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let all = TaskDetailsUsage(
            tokens: 310_000, tokenBudget: 500_000, costUSD: 1.25,
            lastRun: .init(startedAt: start, completedAt: start.addingTimeInterval(21), inputTokens: 85_800)
        ).rows(offersPreview: true)
        #expect(all.map(\.title) == ["Context", "Tokens", "Budget", "Cost", "Last run"])
        #expect(all.map(\.value) == [
            Formatters.formatTokens(85_800), Formatters.formatTokens(310_000), Formatters.formatTokens(500_000),
            "$1.25", "21s"
        ])
        #expect(all.allSatisfy { !$0.value.contains("/") })
        #expect(all.filter(\.opensPreview).map(\.title) == ["Context"])
    }

    @Test("Usage leaves out what there is not, but keeps the way to the preview of the next message")
    func usageWithoutNumbers() {
        #expect(TaskDetailsUsage().rows(offersPreview: false).isEmpty)
        let preview = TaskDetailsUsage().rows(offersPreview: true)
        #expect(preview.map(\.title) == ["Context"])
        #expect(preview.first?.value == "")

        // It runs, in a workspace that cannot send a next message.
        let running = TaskDetailsUsage(
            costUSD: 0.004, lastRun: .init(startedAt: Date(), completedAt: nil, inputTokens: 900)
        ).rows(offersPreview: false)
        #expect(running.map(\.title) == ["Context", "Cost"])
        #expect(running.map(\.opensPreview) == [false, false])
        #expect(running.last?.value == "< $0.01")
    }

    @Test("A length has at most two units", arguments: [
        (-4, "0s"), (0, "0s"), (59, "59s"), (60, "1m 0s"), (185, "3m 5s"), (3_600, "1h 0m"), (7_530, "2h 5m")
    ])
    func runLength(seconds: Int, text: String) {
        #expect(TaskDetailsUsage.duration(seconds) == text)
    }

    // MARK: - Runs in

    @Test("The place is this Mac, or the container by its name")
    func place() {
        #expect(TaskDetailsPlace(.host) == .thisMac)
        let container = WorkspaceExecutionEnvironment(
            id: "image:example/site:1", kind: .dockerImage, displayName: "example/site:1", image: "example/site:1"
        )
        #expect(TaskDetailsPlace(container) == .container("example/site:1"))
        #expect(TaskDetailsPlace(container).title == "example/site:1")
    }

    @Test("A task keeps the place it was made with, a draft without one follows the workspace")
    func placeOfTask() throws {
        let fixture = try TaskDetailsFixture()
        func json(_ image: String) -> String? {
            ExecutionEnvironmentStore.encodeSnapshot(WorkspaceExecutionEnvironment(
                id: "image:\(image)", kind: .dockerImage, displayName: image, image: image
            ))
        }
        let task = try fixture.task("Report")
        #expect(TaskDetailsPlace(task: task, workspace: fixture.workspace) == .thisMac)
        fixture.workspace.activeExecutionEnvironmentJSON = json("example/site:2")
        #expect(TaskDetailsPlace(task: task, workspace: fixture.workspace) == .thisMac)
        task.executionEnvironmentSnapshotJSON = nil
        #expect(TaskDetailsPlace(task: task, workspace: fixture.workspace) == .container("example/site:2"))
        task.status = .completed
        #expect(TaskDetailsPlace(task: task, workspace: fixture.workspace) == .thisMac)
        task.executionEnvironmentSnapshotJSON = json("example/site:1")
        #expect(TaskDetailsPlace(task: task, workspace: fixture.workspace) == .container("example/site:1"))
    }

    @Test("Beside the name only the state of the container is left to say")
    func containerState() {
        #expect(TaskDetailsPlace.state(value: "Container · Ready", selectedTitle: "Container") == "Ready")
        #expect(TaskDetailsPlace.state(value: "Building…", selectedTitle: "Container") == "Building…")
        #expect(TaskDetailsPlace.state(value: "Host", selectedTitle: "Host") == "")
    }

    @Test("The menu of the place ends with the image that a person names")
    func placeMenu() {
        let options: [WorkspaceContainerPresentation.Option] = [
            .init(id: WorkspaceContainerPresentation.Option.hostID, title: "Host", isSelected: true),
            .init(id: "c", title: "Container", isSelected: false)
        ]
        #expect(TaskDetailsContainerRows.menu(options, namesImage: true).map(\.title)
            == ["This Mac", "Container", "Run in a container…"])
        #expect(TaskDetailsContainerRows.menu(options, namesImage: false).map(\.title) == ["This Mac", "Container"])
        #expect(TaskDetailsContainerRows.menu([], namesImage: true).isEmpty)
    }

    @Test("The field for an image says that a task that ran does not move")
    func imageScope() {
        #expect(TaskDetailsPlace.imageScope(isDraft: false)
            == "For new tasks in this workspace. This task stays where it is.")
        #expect(TaskDetailsPlace.imageScope(isDraft: true) == "For this draft and for new tasks in this workspace.")
    }

    // MARK: - Routine

    @Test("The routine that started the task comes before one made from it")
    func routine() throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Weekly report")
        #expect(TaskDetailsRoutine(task: task, schedules: fixture.workspace.schedules) == nil)

        func schedule(_ name: String, from source: AgentTask? = nil, mode: ScheduleResultMode = .newTask) throws -> TaskSchedule {
            let schedule = TaskSchedule(name: name, workspace: fixture.workspace, scheduleType: .daily)
            schedule.sourceTaskID = source?.id
            schedule.resultMode = mode
            fixture.context.insert(schedule)
            try fixture.context.save()
            return schedule
        }
        _ = try schedule("Another task's")
        #expect(TaskDetailsRoutine(task: task, schedules: fixture.workspace.schedules) == nil)

        let made = try schedule("Made from it", from: task)
        let first = try #require(TaskDetailsRoutine(task: task, schedules: fixture.workspace.schedules))
        #expect(first.schedule === made)
        #expect(!first.startsThisTask)

        // A routine that answers in the same conversation starts this very task.
        made.resultMode = .sameThread
        #expect(TaskDetailsRoutine(task: task, schedules: fixture.workspace.schedules)?.startsThisTask == true)

        let origin = try schedule("Started it")
        task.originScheduleID = origin.id
        let started = try #require(TaskDetailsRoutine(task: task, schedules: fixture.workspace.schedules))
        #expect(started.schedule === origin)
        #expect(started.startsThisTask)
        // The same words as on its page.
        let when = RoutineWords().when(RoutineTiming(origin))
        #expect(started.detail == when)
        origin.isEnabled = false
        #expect(started.detail == "\(when) · Off")
    }

    @Test("A deleted routine leaves the way to make a new one")
    func deletedRoutine() throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Weekly report")
        let schedule = TaskSchedule(name: "Weekly", workspace: fixture.workspace, scheduleType: .weekly)
        fixture.context.insert(schedule)
        task.originScheduleID = schedule.id
        try fixture.context.save()
        #expect(TaskDetailsRoutine(task: task, schedules: [schedule]) != nil)
        fixture.context.delete(schedule)
        #expect(TaskDetailsRoutine(task: task, schedules: [schedule]) == nil)
    }

    @Test("A new routine starts from the task and what was said in it")
    func routineDraft() throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Weekly report")
        let draft = TaskDetailsRoutineDraft(task: task, transcript: "--- turn_001.md ---\nDone")
        #expect(draft.id == task.id)
        #expect(draft.name == "Weekly report")
        #expect(draft.conversationContext
            == "Current task goal:\nWeekly report\n\nRecent task conversation transcript:\n--- turn_001.md ---\nDone")
        #expect(TaskDetailsRoutineDraft(task: task, transcript: nil).conversationContext == "Current task goal:\nWeekly report")
    }

    @Test("A new routine runs with what the task ran with")
    func routineDraftAgent() throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Weekly report")
        let skill = Skill(name: "Style guide", skillDescription: "", allowedTools: [])
        fixture.context.insert(skill)
        task.runtimeID = AgentRuntimeID.copilotCLI.rawValue
        task.model = "a-model"
        task.tokenBudget = 9_000
        task.skills = [skill]
        #expect(TaskDetailsRoutineDraft(task: task, transcript: nil).source == RoutineSource(
            taskID: task.id, title: "Weekly report", conversation: "Current task goal:\nWeekly report",
            agent: .fixed(.copilotCLI, model: "a-model"), tokenBudget: 9_000, skillIDs: [skill.id.uuidString]
        ))
        task.model = " "
        #expect(TaskDetailsRoutineDraft(task: task, transcript: nil).agent == .asInNewTasks)
    }
}
