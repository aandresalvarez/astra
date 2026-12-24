import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// One problem is one more row with one fix, and never two.
@Suite("Container problems in the Environment box")
@MainActor
struct WorkspaceDockerProblemTests {
    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        func add() { lock.withLock { _count += 1 } }
    }

    @Test("Docker that is not running has one fix, and the container goes on by itself afterwards")
    func startDocker() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build"); defer { project.remove() }
        let opened = Switch()
        let starter = DockerStarter(runtime: { nil }, isInstalled: { _ in true }, open: { _ in opened.add(); return true })
        let box = try ContainerBoxHarness(project.path, starter: starter); defer { box.cleanup() }
        box.docker.isDown = true
        await box.open()
        #expect(box.problem == nil)
        try box.choose("Container")
        try await box.until("the problem") { box.problem == "Docker is not running [Start Docker]" }
        #expect(box.line == "Run new tasks in · Container")

        let fix = Task { await box.model.fix(.startDocker) }
        try await box.until("Docker to open") { opened.count == 1 && box.row?.problem?.isFixing == true }
        #expect(box.row?.problem?.title == "Starting Docker…")
        box.docker.isDown = false
        await fix.value
        try await box.until("ready") { box.line == "Run new tasks in · Container · Ready" }
        #expect(box.problem == nil)
    }

    @Test("Docker that nothing here can open says so, and coming back later clears it")
    func dockerDoesNotStart() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.isDown = true
        await box.open()
        try box.choose("Container")
        try await box.until("the problem") { box.problem != nil }
        await box.model.fix(.startDocker)
        try await box.until("the answer") { box.problem == "Docker did not start [Retry]" }
        box.docker.isDown = false
        // The person opened it, and came back to ASTRA.
        await box.model.refresh()
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true && box.problem == nil }
    }

    /// Takes its whole timeout over every question, as a daemon that is still starting can.
    private struct HangingRunner: BinaryRunner {
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?) async -> RunResult {
            try? await Task.sleep(for: .seconds(timeout))
            return StatefulFakeDocker.failed("Cannot connect to the Docker daemon")
        }
        func run(path: String, args: [String], timeout: TimeInterval, environment: [String: String]?, stdin: Data?) async -> RunResult {
            await run(path: path, args: args, timeout: timeout, environment: environment)
        }
    }

    @Test("Starting Docker gives up at its deadline, however long each question waits")
    func dockerStartHasADeadline() async throws {
        let runtime = StatefulFakeDocker().runtime
        let preparer = WorkspaceContainerPreparer(
            connection: LocalDockerConnection(runner: HangingRunner(), runtime: { runtime }),
            starter: DockerStarter(runtime: { nil }, isInstalled: { _ in true }, open: { _ in true }),
            answerInterval: .milliseconds(5), startLimit: .milliseconds(200)
        )
        let start = Task { await preparer.startDocker() }
        defer { start.cancel() }
        // Each question alone would wait at least 3 seconds.
        for _ in 0..<100 where preparer.dockerStart != .failed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(preparer.dockerStart == .failed)
    }

    @Test("Opening Docker counts toward the deadline, and asking again meanwhile does not open it twice")
    func dockerOpeningHasTheDeadline() async throws {
        let docker = StatefulFakeDocker()
        docker.isDown = true
        let opened = Switch()
        let preparer = WorkspaceContainerPreparer(
            connection: LocalDockerConnection(runner: docker, runtime: { docker.runtime }),
            // Like `colima start`, which returns when its machine runs.
            starter: DockerStarter(runtime: { nil }, isInstalled: { _ in true }, open: { _ in
                opened.add()
                try? await Task.sleep(for: .seconds(30))
                return true
            }),
            answerInterval: .milliseconds(5), startLimit: .milliseconds(100)
        )
        await preparer.startDocker()
        #expect(preparer.dockerStart == .failed && opened.count == 1)
        docker.isDown = false
        await preparer.startDocker()
        #expect(preparer.dockerStart == .idle && opened.count == 1)
    }

    @Test("A failure is shown once, is not repeated by looking again, and Retry asks again")
    func failureWaitsForRetry() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path, path: .noShell); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        try await box.until("the problem") { box.problem == "The image has no shell [Retry]" }
        let tries = box.docker.calls.count
        await box.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(box.problem != nil)
        #expect(!box.docker.calls.dropFirst(tries).contains { $0.first == "build" })
        box.docker.images = [:]
        await box.model.fix(.retry)
        try await box.until("the build again") { box.docker.count("build") == 2 }
    }

    @Test("Retry gets the container ready again for a task that already ran")
    func retryOnPinnedTask() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path, path: .noShell); defer { box.cleanup() }
        await box.open()
        let task = box.task(.completed)
        await box.open(task)
        try box.choose("Container")
        try await box.until("the problem") { box.problem == "The image has no shell [Retry]" }
        box.docker.images = [:]
        await box.model.fix(.retry)
        try await box.until("the build again") { box.docker.count("build") == 2 }
    }

    @Test("An image without a shell says so")
    func noShell() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path, path: .noShell); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        try await box.until("the problem") { box.problem == "The image has no shell [Retry]" }
        #expect(box.saved.imageDigest == nil)
    }

    @Test("A dev container image without a shell is not shown as ready, built or downloaded",
          arguments: ["F8-dev-container-build", "F7-dev-container-image"])
    func devContainerWithoutShell(fixture: String) async throws {
        let project = try ContainerProjectFixture(fixture); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.onProbe = { _ in
            StatefulFakeDocker.failed("docker: Error response from daemon: exec: \"sh\": executable file not found in $PATH", code: 127)
        }
        await box.open()
        try box.choose("Container")
        try await box.until("the problem") { box.problem == "The image has no shell [Retry]" }
        #expect(box.line?.hasSuffix("Ready") == false)
    }

    @Test("A container ASTRA may not run is one problem, and never reaches Docker")
    func refusedContainer() async throws {
        let project = try ContainerProjectFixture(files: ["notes.txt": "x"]); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        var environment = WorkspaceExecutionEnvironment(id: "image:x", kind: .dockerImage, displayName: "x", image: "python:3.12")
        environment.privileged = true
        box.workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment)
        await box.open()
        #expect(box.problem == "This container cannot run [Retry]")
        #expect(box.row?.problem?.detail.isEmpty == false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(box.docker.calls.isEmpty)
    }

    // MARK: - Google Cloud

    private func bigQueryProject() throws -> ContainerProjectFixture {
        try ContainerProjectFixture(files: [
            ".devcontainer/devcontainer.json": #"{"image": "python:3.12"}"#,
            "dbt_project.yml": "name: fixture\nprofile: fixture\n",
            "profiles.yml": "fixture:\n  outputs:\n    dev:\n      type: bigquery\n      method: oauth\n",
            "requirements.txt": "dbt-bigquery\ngoogle-cloud-bigquery\n"
        ])
    }

    private func googleCloud(_ box: ContainerBoxHarness) -> String? {
        box.row?.details.filter { $0.key == "Google Cloud" }.map { "\($0.value) [\($0.verb?.title ?? "")]" }.joined(separator: ", ")
    }

    @Test("The box says a project will be asked about once, shows the yes, and Disconnect takes it back for new tasks")
    func credentialsAskOnce() async throws {
        let project = try bigQueryProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        try box.writeGoogleCloudFile()
        let credential = ExecutionEnvironmentCredentialProjection.gcpADCID
        await box.open()
        #expect(googleCloud(box) == "", "this Mac needs no word about it")
        try box.choose("Container")
        // Choosing a container connects nothing: the task asks.
        #expect(box.saved.effectiveCredentialProjections.isEmpty)
        #expect(googleCloud(box) == "Asks first []")
        #expect(box.problem == nil)

        let store = ContainerCredentialTrustStore(for: box.store.context)
        try box.store.context.trustingContainerCredential(in: project.path)
        #expect(!store.records().isEmpty)
        await box.open()
        #expect(googleCloud(box) == "Asks first []", "a yes for an image is not one for the project's named one")
        try store.save(.init(subject: .resolve(environment: box.saved, checkout: project.path), answeredAt: Date(), taskID: nil))
        await box.open()
        #expect(googleCloud(box) == "Connected [Disconnect]")

        box.model.setGoogleCloud(connected: false)
        #expect(store.records().isEmpty)
        await box.open()
        #expect(googleCloud(box) == "Not connected [Connect]")
        #expect(box.problem == nil)
        // A launch of a new task neither connects it nor asks.
        let task = box.task()
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).declines(credential, for: task.id))
        #expect(ExecutionEnvironmentCredentialReadinessService.evaluate(
            task: task, codeDirectory: project.path, homeDirectoryPath: box.home.path
        ).state == .notRequired)

        // Connect takes the no back. It is not the yes: the next run asks.
        box.model.setGoogleCloud(connected: true)
        #expect(box.saved.effectiveCredentialProjections.map(\.id) == [credential])
        #expect(googleCloud(box) == "Asks first [Disconnect]")
        #expect(store.records().isEmpty)
    }

    @Test("Not now stays with a draft and with a task that ran, whichever place they are moved to")
    func notNowFollowsTheTask() async throws {
        let project = try bigQueryProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        try box.writeGoogleCloudFile()
        let credential = ExecutionEnvironmentCredentialProjection.gcpADCID
        await box.open()
        try box.choose("Container")
        // The workspace has it connected; the task's person said not now.
        box.model.setGoogleCloud(connected: true)
        for status in [TaskStatus.draft, .completed] {
            let task = box.task(status)
            #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: box.store.context))
            func declined() -> Bool {
                let environment = DockerExecutionPlanner.resolveEnvironment(for: task)
                return environment.declines(credential, for: task.id) && environment.effectiveCredentialProjections.isEmpty
            }
            await box.open(task)
            #expect(googleCloud(box) == "Not connected [Connect]")
            try box.choose("Host")
            #expect(DockerExecutionPlanner.resolveEnvironment(for: task).isHost && declined())
            try box.choose("Container")
            #expect(DockerExecutionPlanner.resolveEnvironment(for: task).isContainerized && declined())
            #expect(googleCloud(box) == "Not connected [Connect]")
        }
        #expect(box.saved.effectiveCredentialProjections.map(\.id) == [credential])

        // An image the person names becomes the workspace's too, which has no task's answer.
        let draft = box.task()
        #expect(ContainerCredentialTrustService.answer(.notNow, task: draft, modelContext: box.store.context))
        await box.open(draft)
        #expect(await box.model.useImage(named: "node:22") == nil)
        let named = DockerExecutionPlanner.resolveEnvironment(for: draft)
        #expect(named.image == "node:22" && named.declines(credential, for: draft.id))
        #expect(box.saved.image == "node:22" && !box.saved.declines(credential, for: draft.id))
    }

    private struct SigningIn: TerminalCommandLaunching {
        let action: @MainActor @Sendable () throws -> Void
        @MainActor func launchInTerminal(command: String) throws { try action() }
        func openTerminalApp() {}
    }

    @Test("Missing credentials are one problem with one fix, which finishes by itself")
    func signIn() async throws {
        let project = try bigQueryProject(); defer { project.remove() }
        @MainActor final class Box { var harness: ContainerBoxHarness? }
        let holder = Box()
        let box = try ContainerBoxHarness(project.path, launcher: SigningIn { try holder.harness?.writeGoogleCloudFile() })
        holder.harness = box
        defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        try await box.until("the problem") { box.problem == "Google Cloud [Sign in to Google Cloud]" }
        // Docker's problem comes first, and is the only one shown.
        box.docker.isDown = true
        await box.open()
        try await box.until("Docker's") { box.problem == "Docker is not running [Start Docker]" }
        box.docker.isDown = false
        await box.open()
        try await box.until("Google's again") { box.problem?.hasPrefix("Google Cloud") == true }

        await box.model.fix(.signInToGoogleCloud)
        #expect(box.problem == nil)
        #expect(googleCloud(box) == "Asks first []")
        #expect(box.saved.effectiveCredentialProjections.isEmpty)
    }
}
