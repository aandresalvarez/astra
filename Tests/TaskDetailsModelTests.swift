import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Task details: facts of the open task only")
@MainActor
struct TaskDetailsModelTests {
    /// Two folders on disk, because a checkout that is gone is not used.
    private struct Checkouts {
        let root: URL
        var main: String { root.appendingPathComponent("site").path }
        var menu: String { root.appendingPathComponent("site-menu").path }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("astra-task-details-\(UUID().uuidString)", isDirectory: true)
            for path in [main, menu] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private final class Made {
        var models: [WorkspaceGitViewModel] = []
    }

    /// Shows whether something still holds the object.
    private final class Weak<Object: AnyObject> {
        private(set) weak var object: Object?
        init(_ object: Object?) { self.object = object }
    }

    /// The real one can ask Docker for an image.
    private func fakeDocker() -> WorkspaceDockerViewModel {
        let docker = StatefulFakeDocker()
        return WorkspaceDockerViewModel(
            preparer: ContainerBoxHarness.preparer(docker),
            imagePreparer: DockerImagePreparationService(
                runner: docker, environment: [:], resolveDockerRuntime: { [docker] _ in docker.runtime }
            )
        )
    }

    /// Writes a draft of a pull request when the test says so.
    private struct Author: GitCommitMessageGenerating, GitPullRequestGenerating {
        let gate: Gate

        func suggestCommitMessage(repoPath: String, diff: String, recentSubjects: [String]) async throws -> CommitSuggestion {
            CommitSuggestion(subject: "Change", body: "", type: "other")
        }

        func suggestPullRequest(
            repoPath: String, branch: String, base: String, log: String, diffStat: String
        ) async throws -> PRSuggestion {
            _ = await gate.search()
            return PRSuggestion(title: "Change the menu", body: "")
        }
    }

    private func model(_ checkouts: Checkouts, made: Made = Made(), author: Gate? = nil) -> TaskDetailsModel {
        let main = checkouts.main
        return TaskDetailsModel(
            makeDocker: fakeDocker,
            makeGit: {
                let fake = TaskDetailsGitFake(
                    repositories: [GitRepositoryInfo(name: "site", path: main)],
                    branch: { ($0 as NSString).lastPathComponent == "site" ? "main" : "menu" }
                )
                fake.remote = author != nil
                fake.branchLog = "Change the menu"
                let git = WorkspaceGitViewModel(git: fake)
                if let author { git.authoringServiceFactory = { Author(gate: author) } }
                made.models.append(git)
                return git
            },
            findContainers: { _ in false }
        )
    }

    @Test("A task in another checkout never gets the branch of the last task")
    func otherCheckout() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let first = try fixture.task("First", checkout: checkouts.main)
        let second = try fixture.task("Second", checkout: checkouts.menu)
        let model = model(checkouts)

        await model.loadChanges(of: first, in: fixture.workspace, isActive: true)
        let git = try #require(model.git(for: first, in: fixture.workspace))
        #expect(await TaskDetailsFixture.wait { git.currentBranch == "main" })
        #expect(TaskDetailsChanges(git)?.branch == "main")

        // The window draws the new task before anything is asked for it.
        #expect(model.git(for: second, in: fixture.workspace) == nil)

        await model.loadChanges(of: second, in: fixture.workspace, isActive: true)
        let other = try #require(model.git(for: second, in: fixture.workspace))
        #expect(other !== git)
        #expect(await TaskDetailsFixture.wait { other.currentBranch == "menu" })
        #expect(git.currentBranch == "main")

        // Back at the first one, what is known about it is there at once.
        #expect(model.git(for: first, in: fixture.workspace) === git)
        model.pause()
    }

    @Test("Two tasks in one checkout share its facts")
    func sameCheckout() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let first = try fixture.task("First", checkout: checkouts.main)
        let second = try fixture.task("Second", checkout: checkouts.main)
        let made = Made()
        let model = model(checkouts, made: made)

        await model.loadChanges(of: first, in: fixture.workspace, isActive: true)
        let git = try #require(model.git(for: first, in: fixture.workspace))
        #expect(model.git(for: second, in: fixture.workspace) === git)
        await model.loadChanges(of: second, in: fixture.workspace, isActive: true)
        #expect(model.git(for: second, in: fixture.workspace) === git)
        #expect(made.models.count == 1)
        model.pause()
    }

    @Test("A draft that moves to another checkout keeps its open popover")
    func movedDraft() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let task = try fixture.task("Draft", checkout: checkouts.main)
        let model = model(checkouts)

        await model.loadChanges(of: task, in: fixture.workspace, isActive: true)
        let git = try #require(model.git(for: task, in: fixture.workspace))
        task.executionRootPath = checkouts.menu
        #expect(model.git(for: task, in: fixture.workspace) === git)
        await model.loadChanges(of: task, in: fixture.workspace, isActive: true)
        #expect(model.git(for: task, in: fixture.workspace) === git)
        #expect(await TaskDetailsFixture.wait { git.currentBranch == "menu" })
        model.pause()
    }

    @Test("A pull request draft waits for the task that asked, also when another task works in its checkout")
    func draftOfAnotherTask() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let workspace = fixture.workspace
        let first = try fixture.task("First", checkout: checkouts.main)
        let second = try fixture.task("Second", checkout: checkouts.menu)
        let gate = Gate()
        let model = model(checkouts, author: gate)

        await model.loadChanges(of: first, in: workspace, isActive: true)
        let git = try #require(model.git(for: first, in: workspace))
        #expect(await TaskDetailsFixture.wait { git.currentBranch == "main" && git.canStartPullRequest })
        let writing = Task { await git.suggestPullRequest() }
        for _ in 0..<2_000 where await gate.waiting == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(git.isSuggestingPR)

        // The second task moves to the checkout of the first.
        await model.loadChanges(of: second, in: workspace, isActive: true)
        second.executionRootPath = checkouts.main
        await model.loadChanges(of: second, in: workspace, isActive: true)
        let other = try #require(model.git(for: second, in: workspace))
        #expect(other !== git)
        #expect(await TaskDetailsFixture.wait { other.currentBranch == "main" })

        // A task that was never open is not shown the draft either.
        let third = try fixture.task("Third", checkout: checkouts.main)
        #expect(model.git(for: third, in: workspace) === other)

        await gate.open()
        await writing.value
        #expect(other.prDraft == nil)
        #expect(model.git(for: first, in: workspace) === git)
        await model.loadChanges(of: first, in: workspace, isActive: true)
        #expect(model.git(for: first, in: workspace) === git)
        #expect(git.presentablePRDraft?.suggestion.title == "Change the menu")
        model.pause()
    }

    @Test("A task that moves to a checkout where a push goes on shows that push")
    func pushInAnotherCheckout() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let workspace = fixture.workspace
        let first = try fixture.task("First", checkout: checkouts.main)
        let second = try fixture.task("Second", checkout: checkouts.menu)
        let model = model(checkouts)

        await model.loadChanges(of: first, in: workspace, isActive: true)
        let git = try #require(model.git(for: first, in: workspace))
        git.isSyncing = true
        await model.loadChanges(of: second, in: workspace, isActive: true)
        #expect(model.git(for: second, in: workspace) !== git)
        second.executionRootPath = checkouts.main
        await model.loadChanges(of: second, in: workspace, isActive: true)
        #expect(model.git(for: second, in: workspace) === git)
        model.pause()
    }

    @Test("Only a draft can still go to another checkout")
    func checkoutChoice() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let draft = try fixture.task("Draft", checkout: checkouts.main)
        let done = try fixture.task("Done", checkout: checkouts.main)
        draft.status = .draft
        done.status = .completed
        try fixture.context.save()
        let model = model(checkouts)

        #expect(!model.canChooseCheckout(for: draft))
        await model.loadChanges(of: draft, in: fixture.workspace, isActive: true)
        #expect(model.canChooseCheckout(for: draft))
        #expect(!model.canChooseCheckout(for: done))
        draft.status = .running
        #expect(!model.canChooseCheckout(for: draft))
        await model.loadChanges(of: done, in: fixture.workspace, isActive: true)
        #expect(!model.canChooseCheckout(for: done))
        model.pause()
    }

    @Test("What is wrong with the worktree of a task is not said of another task in the same checkout")
    func worktreeProblem() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let good = try fixture.task("Good", checkout: checkouts.main)
        let damaged = try fixture.task("Damaged", checkout: checkouts.main)
        fixture.context.insert(TaskEvent(task: damaged, eventType: TaskEventTypes.Task.worktreePrepared, payload: "{"))
        try fixture.context.save()
        let made = Made()
        let model = model(checkouts, made: made)

        await model.loadChanges(of: good, in: fixture.workspace, isActive: true)
        #expect(model.worktreeProblem(of: good) == nil)
        await model.loadChanges(of: damaged, in: fixture.workspace, isActive: true)
        #expect(made.models.count == 1)
        #expect(model.worktreeProblem(of: damaged) != nil)
        #expect(model.worktreeProblem(of: good) == nil)
        await model.loadChanges(of: good, in: fixture.workspace, isActive: true)
        #expect(model.worktreeProblem(of: good) == nil)
        model.pause()
    }

    @Test("A deleted task is let go, also while no column is on screen")
    func deletedTask() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let workspace = fixture.workspace
        let gone = try fixture.task("Gone", checkout: checkouts.main)
        let other = try fixture.task("Other", checkout: checkouts.menu)
        let made = Made()
        let model = model(checkouts, made: made)
        await model.loadChanges(of: other, in: workspace, isActive: true)
        await model.loadChanges(of: gone, in: workspace, isActive: true)
        await model.loadContainers(of: gone, in: workspace)
        let docker = model.docker
        model.nameImage(for: gone, in: workspace)
        model.rest()

        let kept = Weak(made.models.first), dropped = Weak(made.models.last)
        made.models = []
        fixture.context.delete(gone)
        try fixture.context.save()
        #expect(await TaskDetailsFixture.wait { dropped.object == nil })
        #expect(kept.object != nil)
        // The field for an image is about the workspace, which is still there.
        #expect(model.docker === docker)
        #expect(docker.showsImageComposer(for: workspace))
        #expect(model.git(for: other, in: workspace) === kept.object)
    }

    @Test("A removed workspace is let go")
    func removedWorkspace() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let task = try fixture.task("Task", checkout: checkouts.main)
        let made = Made()
        let model = model(checkouts, made: made)
        await model.loadChanges(of: task, in: fixture.workspace, isActive: true)
        await model.loadContainers(of: task, in: fixture.workspace)
        model.showNewWork(true, in: fixture.workspace)
        model.rest()

        let git = Weak(made.models.last), docker = Weak(model.docker)
        made.models = []
        fixture.context.delete(fixture.workspace)
        try fixture.context.save()
        #expect(await TaskDetailsFixture.wait { git.object == nil && docker.object == nil })
        #expect(model.docker.presentation == nil)
    }

    @Test("Only when the last column goes is the work of a column stopped")
    func columns() async throws {
        let fixture = try TaskDetailsFixture()
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })
        await model.loadContainers(of: try fixture.task("Task"), in: fixture.workspace)
        model.columnAppeared()
        model.showNewWork(true, in: fixture.workspace)

        // One column takes the place of another, in either order.
        model.columnAppeared()
        model.columnDisappeared()
        model.columnDisappeared()
        model.columnAppeared()
        for _ in 0..<20 { await Task.yield() }
        #expect(model.newWorkContainers(for: fixture.workspace) != nil)

        model.columnDisappeared()
        #expect(await TaskDetailsFixture.wait { model.newWorkContainers(for: fixture.workspace) == nil })
    }

    @Test("Only a few checkouts are kept")
    func keptCheckouts() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let model = model(checkouts)
        var tasks: [AgentTask] = []
        for index in 0..<6 {
            let task = try fixture.task("Task \(index)", checkout: checkouts.menu + "/\(index)")
            tasks.append(task)
            await model.loadChanges(of: task, in: fixture.workspace, isActive: true)
        }
        #expect(tasks.map { model.git(for: $0, in: fixture.workspace) != nil } == [false, false, true, true, true, true])
        model.pause()
    }

    @Test("The container rows are about the open task, and absent without a container")
    func containers() async throws {
        let fixture = try TaskDetailsFixture()
        let plain = try fixture.task("Plain")
        let contained = try fixture.task("Contained")
        contained.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(
            WorkspaceExecutionEnvironment(id: "image:example/site:1", kind: .dockerImage, displayName: "example/site:1")
        )
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })

        await model.loadContainers(of: plain, in: fixture.workspace)
        #expect(model.containers(for: plain) == nil)
        await model.loadContainers(of: contained, in: fixture.workspace)
        #expect(model.containers(for: contained) != nil)
        #expect(model.containers(for: plain) == nil)
        await model.loadContainers(of: plain, in: fixture.workspace)
        #expect(model.containers(for: contained) == nil)
    }

    @Test("The image has a row of its own only when no menu can hold it")
    func imageRow() async throws {
        let fixture = try TaskDetailsFixture()
        let plain = try fixture.task("Plain")
        let contained = try fixture.task("Contained")
        contained.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(
            WorkspaceExecutionEnvironment(id: "image:example/site:1", kind: .dockerImage, displayName: "example/site:1")
        )
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })

        // Not before it is known that the project has no container.
        #expect(!model.needsImageRow(for: plain, in: fixture.workspace))
        await model.loadContainers(of: plain, in: fixture.workspace)
        #expect(model.needsImageRow(for: plain, in: fixture.workspace))

        #expect(!model.needsImageRow(for: contained, in: fixture.workspace))
        await model.loadContainers(of: contained, in: fixture.workspace)
        #expect(model.docker.presentation?.options.isEmpty == false)
        #expect(!model.needsImageRow(for: contained, in: fixture.workspace))
    }

    @Test("The field for an image stays with the task where it was opened")
    func imageField() async throws {
        let fixture = try TaskDetailsFixture()
        let first = try fixture.task("First")
        let second = try fixture.task("Second")
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })
        await model.loadContainers(of: first, in: fixture.workspace)
        #expect(!model.showsImageField(for: first, in: fixture.workspace))
        model.nameImage(for: first, in: fixture.workspace)
        #expect(model.showsImageField(for: first, in: fixture.workspace))

        #expect(!model.showsImageField(for: second, in: fixture.workspace))
        await model.loadContainers(of: second, in: fixture.workspace)
        #expect(!model.showsImageField(for: second, in: fixture.workspace))
        await model.loadContainers(of: first, in: fixture.workspace)
        #expect(!model.showsImageField(for: first, in: fixture.workspace))
        model.nameImage(for: first, in: fixture.workspace)
        #expect(model.showsImageField(for: first, in: fixture.workspace))
        model.docker.cancelImageRequest(for: fixture.workspace)
        #expect(!model.showsImageField(for: first, in: fixture.workspace))
    }

    @Test("An image is for new tasks: a task that ran stays, and new tasks can go back to this Mac")
    func namedImage() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let workspace = fixture.workspace
        let task = try fixture.task("Ran")
        task.status = .completed
        let place = task.executionEnvironmentSnapshotJSON
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })
        await model.loadContainers(of: task, in: workspace)
        model.nameImage(for: task, in: workspace)
        model.docker.requestImage(named: "python:3.12", for: workspace)
        #expect(await TaskDetailsFixture.wait { !model.showsImageField(for: task, in: workspace) })
        #expect(TaskDetailsPlace(newWorkIn: workspace) == .container("python:3.12"))
        #expect(TaskDetailsPlace(task: task, workspace: workspace) == .thisMac)
        #expect(task.executionEnvironmentSnapshotJSON == place)

        // The window sees the new default and asks again.
        await model.loadContainers(of: task, in: workspace)
        #expect(model.containers(for: task) != nil)
        #expect(model.newWorkContainers(for: workspace) == nil)
        model.showNewWork(true, in: workspace)
        let newWork = try #require(model.newWorkContainers(for: workspace))
        newWork.select(WorkspaceContainerPresentation.Option.hostID)
        #expect(TaskDetailsPlace(newWorkIn: workspace) == .thisMac)
        #expect(task.executionEnvironmentSnapshotJSON == place)

        // The image is still a choice, and the rows stay.
        await model.loadContainers(of: task, in: workspace)
        #expect(model.containers(for: task) != nil)
        #expect(model.docker.presentation?.options.count == 2)
        model.showNewWork(false, in: workspace)
        #expect(model.newWorkContainers(for: workspace) == nil)
    }

    @Test("The project's folders are searched for containers once, until the person comes back to the app")
    func containerSearch() async throws {
        let fixture = try TaskDetailsFixture()
        let searches = Counter()
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in await searches.add(); return false })
        for title in ["One", "Two", "Three"] {
            await model.loadContainers(of: try fixture.task(title), in: fixture.workspace)
        }
        #expect(await searches.count == 1)
        fixture.workspace.additionalPaths = ["/tmp/astra-task-details/docs"]
        await model.loadContainers(of: try fixture.task("Four"), in: fixture.workspace)
        #expect(await searches.count == 2)
        await model.loadContainers(of: try fixture.task("Five"), in: fixture.workspace, looksAgain: true)
        #expect(await searches.count == 3)
    }

    @Test("A search that ends after the person went to another task changes nothing")
    func lateContainerSearch() async throws {
        let fixture = try TaskDetailsFixture()
        let first = try fixture.task("First")
        let second = try fixture.task("Second")
        let gate = Gate()
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in await gate.search() })

        await gate.open()
        await model.loadContainers(of: first, in: fixture.workspace)
        #expect(model.containers(for: first) != nil)
        await gate.close()
        let late = Task { await model.loadContainers(of: first, in: fixture.workspace, looksAgain: true) }
        for _ in 0..<2_000 where await gate.waiting == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        await model.loadContainers(of: second, in: fixture.workspace)
        #expect(model.containers(for: second) != nil)
        await gate.open()
        await late.value
        #expect(model.containers(for: second) != nil)
        #expect(model.containers(for: first) == nil)
    }

    @Test("The page of a task shows its preview once for each request, and not that of another task")
    func contextPreview() throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Open")
        let other = try fixture.task("Other")
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })
        #expect(!model.takeContextPreviewRequest(of: task))

        model.showContextPreview(of: task)
        #expect(!model.takeContextPreviewRequest(of: other))
        #expect(model.takeContextPreviewRequest(of: task))
        #expect(!model.takeContextPreviewRequest(of: task))
    }

    @Test("Servers belong to the workspace they were read for")
    func servers() async throws {
        let checkouts = try Checkouts()
        defer { checkouts.remove() }
        let fixture = try TaskDetailsFixture(primaryPath: checkouts.main)
        let other = Workspace(name: "Other", primaryPath: checkouts.menu)
        fixture.context.insert(other)
        SSHConnectionManager.save([SSHConnection(name: "Build", host: "build.example.org")], workspacePath: checkouts.main)
        let model = TaskDetailsModel(makeDocker: fakeDocker, findContainers: { _ in false })

        await model.loadServers(workspacePath: checkouts.main)
        #expect(model.servers(for: fixture.workspace).map(\.name) == ["Build"])
        #expect(model.servers(for: other).isEmpty)
    }

    /// A folder search that finds a container, and ends when it is let through.
    private actor Gate {
        private var isOpen = false
        private var searches: [CheckedContinuation<Void, Never>] = []
        var waiting: Int { searches.count }

        func search() async -> Bool {
            if !isOpen { await withCheckedContinuation { searches.append($0) } }
            return true
        }

        func open() {
            isOpen = true
            searches.forEach { $0.resume() }
            searches = []
        }

        func close() { isOpen = false }
    }

    private actor Counter {
        private(set) var count = 0
        func add() { count += 1 }
    }
}
