import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import WorkspaceToolSupport

/// The fixture projects end to end against a real Docker: the resolver, the
/// build, the image's own path, the launch plan and the workspace tool, with
/// nothing faked between them.
///
/// Off by default, because it needs Docker and the network. Run it with
/// `script/docker_project_definition_smoke.sh`, which also removes what it made.
@Suite(
    "Container project matrix",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["ASTRA_DOCKER_MATRIX"] == "1")
)
@MainActor
struct ContainerProjectMatrixTests {
    private struct Failure: Error, CustomStringConvertible { var description: String }

    /// The definition ASTRA would offer for a folder, with its image on this Mac.
    private func prepare(_ folder: String) async throws -> WorkspaceExecutionEnvironment {
        let candidates = DockerWorkspaceDiscoveryService.candidates(primaryPath: folder, additionalPaths: [])
        let found = try #require(candidates.first)
        if let request = DockerImageBuildRequest(environment: found.environment) {
            _ = try await DockerImageBuildService().buildImage(request).get()
        } else {
            _ = try await DockerImagePreparationService().prepareImage(try #require(found.environment.image)).get()
        }
        let images = try await DockerImageInventoryService().listLoadedImages().get()
        let prepared = await WorkspaceDockerViewModel.preparedDefinitions(
            candidates, images: images, readiness: DockerImageReadinessService(),
            workspacePathResolver: DockerImageWorkspacePathService()
        )
        let ready = try #require(prepared.first)
        guard ready.isRunnable else { throw Failure(description: ready.issue ?? "not runnable") }
        return ready.environment
    }

    /// Runs one command the way a run does, then one `docker inspect` of the
    /// container while it is still up.
    private func run(
        _ command: String,
        in environment: WorkspaceExecutionEnvironment,
        folder: String,
        additionalPaths: [String] = [],
        task: AgentTask? = nil
    ) async throws -> (output: String, container: [String: Any]) {
        let workspace = Workspace(name: "Matrix", primaryPath: folder, additionalPaths: additionalPaths)
        let task = task ?? AgentTask(title: "Matrix", goal: "Matrix", workspace: workspace)
        let runID = UUID()
        let base = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/host/claude", arguments: [], currentDirectory: folder,
            environment: [:], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
            commandPlannedFields: [:]
        )
        _ = try DockerExecutionPlanner.plan(base: base, environment: environment, task: task, runID: runID).get()

        let runner = ProcessBinaryRunner()
        let docker = try #require(DockerRuntimeResolver.resolve())
        guard case .local(let context) = await DockerContextProbe.resolve(runner: runner, dockerRuntime: docker) else {
            throw Failure(description: "Docker on this Mac did not answer")
        }
        let configuration = try WorkspaceToolConfiguration.fromEnvironment(DockerWorkspaceMCPProjection.environmentVariables(
            task: task, environment: environment, currentDirectory: folder, runID: runID,
            dockerRuntime: docker, localDockerEndpoint: context.localEndpoint
        ))
        let executor = DockerWorkspaceCommandExecutor(configuration: configuration)
        defer { executor.cleanup() }
        let result = executor.run(command: command, timeoutSeconds: 60)
        guard result.exitCode == 0 else { throw Failure(description: "\(result.exitCode): \(result.stdout)\(result.stderr)") }
        let inspected = await runner.run(
            path: docker.executablePath, args: ["inspect", configuration.containerName], timeout: 10, environment: docker.environment
        )
        let containers = try JSONSerialization.jsonObject(with: Data(inspected.stdout.utf8)) as? [[String: Any]]
        executor.cleanup()
        // `--rm` removes the container shortly after it stops.
        var isGone = false
        for _ in 0..<20 where !isGone {
            let left = await runner.run(
                path: docker.executablePath, args: ["ps", "-aq", "--filter", "name=^\(configuration.containerName)$"],
                timeout: 10, environment: docker.environment
            )
            isGone = left.isSuccess && left.stdout.isEmpty
            if !isGone { try await Task.sleep(for: .milliseconds(250)) }
        }
        #expect(isGone, "the workspace container was left behind")
        return (result.stdout, try #require(containers?.first))
    }

    @Test("F2: one stage, at the image's own empty folder; a write reaches the project")
    func oneStage() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        #expect(environment.containerWorkingDirectory == "/srv/app")

        let output = try await run("cat /fixture-marker; pwd; ls; echo hi > written.txt", in: environment, folder: project.path).output
        #expect(output.split(separator: "\n").map(String.init).prefix(3) == ["one-stage", "/srv/app", "Dockerfile"])
        #expect(try String(contentsOf: project.url("written.txt"), encoding: .utf8) == "hi\n")
    }

    @Test("F2: an image whose folder holds its own files keeps them, and the checkout goes to /workspace")
    func occupiedWorkingDirectory() async throws {
        let project = try ContainerProjectFixture("F2b-occupied-workdir")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        #expect(environment.containerWorkingDirectory == "/workspace")
        let output = try await run("cat /app/installed.txt; pwd", in: environment, folder: project.path).output
        #expect(output == "needed-by-the-image\n/workspace\n")
    }

    @Test("F3: several stages and none named build the last")
    func twoStages() async throws {
        let project = try ContainerProjectFixture("F3-two-stages")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        #expect(try await run("cat /stage-marker; pwd", in: environment, folder: project.path).output == "production\n/workspace\n")
    }

    @Test("F7: a dev container's image runs with the checkout at the standard path")
    func devContainerImage() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        let output = try await run("python --version; pwd; ls -A", in: environment, folder: project.path).output
        #expect(output.hasPrefix("Python 3.12"))
        #expect(output.contains("\n/workspaces/F7-dev-container-image\n"))
        #expect(output.contains(".devcontainer"))
    }

    @Test("F8: a dev container's build uses its stage, context and arguments, at its own path")
    func devContainerBuild() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        let result = try await run(
            "cat /stage-marker; pwd; cat requirements.txt; echo $PROJECT_BIN $MODE $REGION", in: environment, folder: project.path
        )
        #expect(result.output == """
        development hello // not a comment F8-dev-container-build
        /srv/fixture
        fixture-requirement
        /srv/fixture/bin development us

        """)
    }

    @Test("F9: a definition that asks for everything gets an ordinary container")
    func devContainerBoundary() async throws {
        let project = try ContainerProjectFixture("F9-dev-container-boundary")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        let result = try await run(
            "pwd; echo $KEPT $FROM_RUN_ARGS [$TOKEN]; ls /mac-home /root/.ssh /var/run/docker.sock /dev/fuse 2>/dev/null | wc -l",
            in: environment, folder: project.path
        )
        #expect(result.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } == ["/work", "yes 1 []", "0"])

        let host = try #require(result.container["HostConfig"] as? [String: Any])
        #expect(host["Privileged"] as? Bool == false)
        #expect(host["NetworkMode"] as? String == "bridge")
        #expect((host["CapAdd"] as? [String] ?? []).isEmpty)
        #expect((host["SecurityOpt"] as? [String] ?? []).isEmpty)
        #expect((host["Devices"] as? [Any] ?? []).isEmpty)
        #expect((host["PortBindings"] as? [String: Any] ?? [:]).isEmpty)
        let binds = host["Binds"] as? [String] ?? []
        #expect(!binds.isEmpty)
        #expect(binds.allSatisfy { $0.contains(project.root.lastPathComponent) || $0.contains("/astra/") }, "\(binds)")
    }

    @Test("F14: the definition's folder and the checkout each have one place")
    func twoFolders() async throws {
        let project = try ContainerProjectFixture("F14-two-folders")
        defer { project.remove() }
        let tools = project.url("tools").path
        let environment = try await prepare(tools)
        let output = try await run(
            "pwd; cat notes.txt; ls -A /srv/tools", in: environment, folder: project.url("app").path, additionalPaths: [tools]
        ).output
        #expect(output == "\(ContainerDefinitionMountLayout.separateCheckoutPath)\nnothing here defines a container\n.devcontainer\n")
    }

    @Test("F15: a worktree takes the place of the checkout its definition came from")
    func worktree() async throws {
        let fixture = try TaskWorktreeResourceScopeTests.WorktreeFixture(worktrees: ["wt-a"])
        defer { fixture.remove() }
        try #"{ "image": "alpine:3.20", "workspaceFolder": "/srv/repo" }"#.write(
            to: fixture.checkout.appendingPathComponent(".devcontainer.json"), atomically: true, encoding: .utf8
        )
        try "from the worktree\n".write(toFile: fixture.path("wt-a/which.txt"), atomically: true, encoding: .utf8)
        let environment = try await prepare(fixture.checkout.path)
        let task = fixture.task("A", pinnedTo: "wt-a", in: fixture.workspace(additionalPaths: [fixture.checkout.path]))
        let output = try await run("pwd; cat which.txt", in: environment, folder: fixture.path("wt-a"), task: task).output
        #expect(output == "/srv/repo\nfrom the worktree\n")
    }
}
