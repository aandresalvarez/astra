import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The Environment box over a Docker that remembers: nothing
/// between the row and Docker's command line is replaced.
@MainActor
final class ContainerBoxHarness {
    struct FixedPath: DockerImageWorkspacePathResolving {
        var answer: DockerImageWorkspace? = .folder("/app")
        func workspace(inImage image: String) async -> DockerImageWorkspace? {
            #expect(image.hasPrefix("sha256:"), "Only an ID always means the image that was just checked")
            return answer
        }
    }

    struct NoTerminal: TerminalCommandLaunching {
        @MainActor func launchInTerminal(command: String) throws {}
        func openTerminalApp() {}
    }

    /// A Mac without Docker's Compose plugin.
    struct NoCompose: ComposeProjectReading {
        func project(files: [String], folder: String) async -> Result<ComposeProject, ComposeReadFailure> { .failure(.pluginMissing) }
    }

    let store: HeadlessChatHarness
    /// Every store stays until the process ends. The view model's refresh is
    /// not awaited by `show`, so it can resume after its test; a freed store
    /// would make its workspace trap there, in whichever test runs next.
    private static var kept: [HeadlessChatHarness] = []
    let docker = StatefulFakeDocker()
    let workspace: Workspace
    let preparer: WorkspaceContainerPreparer
    let model: WorkspaceDockerViewModel
    let home: URL

    init(
        _ folder: String, additionalPaths: [String] = [],
        starter: DockerStarter = DockerStarter(runtime: { nil }, isInstalled: { _ in false }, open: { _ in false }),
        path: DockerImageWorkspace? = .folder("/app"), launcher: any TerminalCommandLaunching = NoTerminal(),
        compose: any ComposeProjectReading = NoCompose()
    ) throws {
        store = try HeadlessChatHarness(persistentStore: true)
        Self.kept.append(store)
        home = store.rootURL.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        workspace = Workspace(name: "Project", primaryPath: folder, additionalPaths: additionalPaths)
        store.context.insert(workspace)
        try store.context.save()
        preparer = Self.preparer(docker, starter: starter, path: path)
        model = WorkspaceDockerViewModel(
            preparer: preparer,
            imagePreparer: DockerImagePreparationService(
                runner: docker, environment: [:], resolveDockerRuntime: { [docker] _ in docker.runtime }
            ),
            googleCloud: GoogleCloudSignIn(
                homeDirectory: home.path, launcher: launcher, detectExecutable: { _ in "/usr/bin/gcloud" }, checks: 200,
                interval: .milliseconds(5)
            ),
            composeReader: compose
        )
    }

    static func preparer(
        _ docker: StatefulFakeDocker,
        starter: DockerStarter = DockerStarter(runtime: { nil }, isInstalled: { _ in false }, open: { _ in false }),
        path: DockerImageWorkspace? = .folder("/app")
    ) -> WorkspaceContainerPreparer {
        WorkspaceContainerPreparer(
            service: WorkspaceContainerService(runner: docker),
            connection: LocalDockerConnection(runner: docker, runtime: { docker.runtime }),
            paths: FixedPath(answer: path), starter: starter, answerInterval: .milliseconds(5)
        )
    }

    func cleanup() { store.cleanup() }

    /// Shows a task or new work, and reads the project.
    func open(_ task: AgentTask? = nil) async {
        model.show(workspace, selectedTask: task)
        await model.refresh()
    }

    func task(_ status: TaskStatus = .draft) -> AgentTask {
        let task = AgentTask(title: "Task", goal: "Task", workspace: workspace)
        task.status = status
        store.context.insert(task)
        return task
    }

    var row: WorkspaceContainerPresentation? { model.presentation }
    /// The row as a person reads it.
    var line: String? { row.map { "\($0.title) · \($0.value)" } }
    var options: [String] { row?.options.map(\.title) ?? [] }
    var problem: String? { row?.problem.map { "\($0.title) [\($0.fix.title)]" } }
    var saved: WorkspaceExecutionEnvironment { ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON) }

    func choose(_ title: String) throws {
        model.select(try #require(row?.options.first { $0.title == title }).id)
    }

    /// Counts looks and not seconds, so a busy machine only makes it slower.
    func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Still waiting for: \(what). The box says \(line ?? "nothing"), \(problem ?? "no problem").")
        throw CancellationError()
    }

    func writeGoogleCloudFile() throws {
        let folder = home.appendingPathComponent(".config/gcloud", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "{}".write(to: folder.appendingPathComponent("application_default_credentials.json"), atomically: true, encoding: .utf8)
    }
}
