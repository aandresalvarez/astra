import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// What a run gets from a project's container definition: the build, the
/// mounts, the variables and the words in the prompt.
@Suite("Container definition planning")
@MainActor
struct ContainerDefinitionPlanningTests {
    private func definition(_ project: ContainerProjectFixture, at folder: String? = nil) throws -> WorkspaceExecutionEnvironment {
        let found = ContainerDefinitionResolver.definitions(
            folder: folder ?? project.path, title: "App", hostEnvironment: ["HOME": "/Users/me"]
        )
        return try #require(found.first { $0.isUsable }).environment
    }

    private func base(_ folder: String) -> AgentRuntimeProcessLaunchPlan {
        AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/host/claude", arguments: ["--print"],
            currentDirectory: folder, environment: [:], browserShimDirectory: nil, providerVersion: nil,
            parsesJSONLines: false, commandPlannedFields: ["provider": "host"]
        )
    }

    private func plan(
        _ environment: WorkspaceExecutionEnvironment, task: AgentTask, in folder: String
    ) -> Result<AgentRuntimeProcessLaunchPlan, DockerExecutionPlanningError> {
        DockerExecutionPlanner.plan(base: base(folder), environment: environment, task: task, runID: UUID())
    }

    private func failure(
        _ result: Result<AgentRuntimeProcessLaunchPlan, DockerExecutionPlanningError>
    ) -> DockerExecutionPlanningError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    private func same(_ one: String?, _ other: String) -> Bool {
        one.map { ExecutionSandbox.canonicalize($0) ?? $0 } == (ExecutionSandbox.canonicalize(other) ?? other)
    }

    // MARK: - Build

    @Test("F8: the build passes the stage, the context and every argument as its own word")
    func buildRequest() throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let environment = try definition(project)
        let request = try #require(DockerImageBuildRequest(environment: environment))

        #expect(request.dockerArguments == [
            "build", "-t", try #require(environment.image), "-f", project.url("docker/Dockerfile").path,
            "--target", "development",
            "--build-arg", "FOLDER=F8-dev-container-build", "--build-arg", "GREETING=hello // not a comment",
            project.path
        ])
    }

    @Test("F2: a plain Dockerfile's build is what it was before, apart from the tag")
    func plainBuildRequest() throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let environment = try definition(project)
        #expect(DockerImageBuildRequest(environment: environment)?.dockerArguments == [
            "build", "-t", try #require(environment.image), "-f", project.url("Dockerfile").path, project.path
        ])
    }

    @Test("An image a person named is never built")
    func namedImageHasNoBuild() {
        #expect(DockerImageBuildRequest(environment: WorkspaceExecutionEnvironment(
            id: "image:x", kind: .dockerImage, displayName: "x", sourcePath: "/tmp/x", image: "x", dockerfilePath: "/tmp/x/Dockerfile"
        )) == nil)
    }

    // MARK: - Mount path

    @Test("F7 and F8: the checkout is mounted at the path the dev container uses", arguments: [
        ("F7-dev-container-image", "/workspaces/F7-dev-container-image"), ("F8-dev-container-build", "/srv/fixture")
    ])
    func checkoutAtTheResolvedPath(name: String, path: String) throws {
        let project = try ContainerProjectFixture(name)
        defer { project.remove() }
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path))
        let planned = try plan(try definition(project), task: task, in: project.path).get()

        #expect(planned.commandPlannedFields["container_workdir"] == path)
        #expect(planned.commandPlannedFields["execution_environment_kind"] == "devcontainer")
        #expect(planned.pathMapper?.containerPath(forHostPath: project.path) == path)
        let workspace = planned.executionEnvironment.mounts.filter { $0.role == .workspace }
        #expect(workspace.map(\.containerPath) == [path])
        // Volumes are recorded, not mounted yet, so none may look mounted.
        #expect(!planned.executionEnvironment.mounts.contains { $0.containerPath.hasSuffix("/.venv") })
    }

    @Test("F14: a definition in another folder keeps its own path, and the checkout gets one beside it")
    func definitionInAnotherFolder() throws {
        let project = try ContainerProjectFixture("F14-two-folders")
        defer { project.remove() }
        let app = project.url("app").path
        let tools = project.url("tools").path
        let task = AgentTask(
            title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: app, additionalPaths: [tools])
        )
        let planned = try plan(try definition(project, at: tools), task: task, in: app).get()
        let mounts = planned.executionEnvironment.mounts

        #expect(same(mounts.first { $0.containerPath == "/srv/tools" }?.hostPath, tools))
        #expect(same(mounts.first { $0.containerPath == ContainerDefinitionMountLayout.separateCheckoutPath }?.hostPath, app))
        #expect(planned.commandPlannedFields["container_workdir"] == ContainerDefinitionMountLayout.separateCheckoutPath)
        // One folder, one place: the agent never sees two paths for a file.
        #expect(mounts.filter { same($0.hostPath, tools) }.count == 1)
        #expect(mounts.filter { same($0.hostPath, app) }.count == 1)

        // The prompt names the paths the launch makes, not the definition's alone.
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(try definition(project, at: tools))
        let text = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: app)).text
        #expect(text.contains("Container working directory: \(ContainerDefinitionMountLayout.separateCheckoutPath)\n"))
        #expect(text.contains("is mounted at /srv/tools."))
    }

    @Test("A checkout inside the definition's folder keeps its place there")
    func checkoutInsideTheDefinitionFolder() throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer.json": #"{ "image": "alpine:3.20", "workspaceFolder": "/srv/all" }"#, "repo/README.md": "x"
        ])
        defer { project.remove() }
        let repo = project.url("repo").path
        let task = AgentTask(
            title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: repo, additionalPaths: [project.path])
        )
        let mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: repo, environment: try definition(project), task: task
        )
        #expect(same(mounts.first { $0.containerPath == "/srv/all" }?.hostPath, project.path))
        #expect(same(mounts.first { $0.containerPath == "/srv/all/repo" }?.hostPath, repo))
        #expect(Set(mounts.map(\.containerPath)).count == mounts.count)
    }

    @Test("A read-only input is read-only at every path a nested definition folder gives it", arguments: ["tools/reference.txt", "tools"])
    func readOnlyInputInANestedFolder(input: String) throws {
        let project = try ContainerProjectFixture(files: [
            "tools/.devcontainer.json": #"{ "image": "alpine:3.20", "workspaceFolder": "/srv/tools" }"#,
            "tools/reference.txt": "x"
        ])
        defer { project.remove() }
        let tools = project.url("tools").path
        let task = AgentTask(
            title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path, additionalPaths: [tools])
        )
        let environment = try definition(project, at: tools)
        let mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: project.path, environment: environment, task: task,
            additionalReadOnlyInputPaths: [project.url(input).path]
        )

        let checkout = ContainerDefinitionMountLayout.separateCheckoutPath
        #expect(mounts.first { $0.containerPath == checkout }?.access == .readWrite)
        let paths = mounts.filter { same($0.hostPath, project.url(input).path) && $0.access == .readOnly }.map(\.containerPath)
        #expect(Set(paths) == ["/srv/\(input)", "\(checkout)/\(input)"])
        #expect(Set(mounts.map(\.containerPath)).count == mounts.count)
        let boundary = ReadOnlyInputEnforcementBoundary(paths: [project.url(input).path], executionEnvironment: environment)
        #expect(boundary.unprotectedContainerPaths(in: mounts).isEmpty)
    }

    @Test("A definition whose folder the task cannot reach gives its path to the checkout")
    func definitionFolderNoLongerInTheWorkspace() throws {
        let project = try ContainerProjectFixture("F14-two-folders")
        defer { project.remove() }
        let app = project.url("app").path
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: app))
        let mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: app, environment: try definition(project, at: project.url("tools").path), task: task
        )
        #expect(same(mounts.first { $0.containerPath == "/srv/tools" }?.hostPath, app))
        #expect(!mounts.contains { same($0.hostPath, project.url("tools").path) })
    }

    @Test("F15: a task pinned to a worktree mounts the worktree at the definition's path")
    func worktreeTakesTheDefinitionPath() throws {
        let fixture = try TaskWorktreeResourceScopeTests.WorktreeFixture(worktrees: ["wt-a", "wt-b"])
        defer { fixture.remove() }
        let definitionFile = fixture.checkout.appendingPathComponent(".devcontainer.json")
        try #"{ "image": "alpine:3.20", "workspaceFolder": "/srv/repo" }"#
            .write(to: definitionFile, atomically: true, encoding: .utf8)
        let found = ContainerDefinitionResolver.definitions(folder: fixture.checkout.path, title: "App")
        let environment = try #require(found.first?.environment)
        let workspace = fixture.workspace(additionalPaths: [fixture.checkout.path])

        for name in ["wt-a", "wt-b"] {
            let task = fixture.task(name, pinnedTo: name, in: workspace)
            let planned = try plan(environment, task: task, in: fixture.path(name)).get()
            let mounts = planned.executionEnvironment.mounts
            #expect(planned.commandPlannedFields["container_workdir"] == "/srv/repo")
            #expect(same(mounts.first { $0.containerPath == "/srv/repo" }?.hostPath, fixture.path(name)))
            // The checkout it came from is never writable from here.
            #expect(!mounts.contains { same($0.hostPath, fixture.checkout.path) && $0.access == .readWrite })
        }
    }

    // MARK: - Boundary

    @Test("The planner's refusals hold for a project definition, whatever the saved copy says")
    func refusals() throws {
        let project = try ContainerProjectFixture("F7-dev-container-image")
        defer { project.remove() }
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path))
        func refused(_ change: (inout WorkspaceExecutionEnvironment) -> Void) throws -> DockerExecutionPlanningError? {
            var environment = try definition(project)
            change(&environment)
            return failure(plan(environment, task: task, in: project.path))
        }

        #expect(try refused { $0.privileged = true } == .privilegedDenied)
        #expect(try refused { $0.networkMode = "host" } == .hostNetworkDenied)
        #expect(try refused { $0.image = nil } == .missingImage(try definition(project).id))
        #expect(try refused { $0.containerWorkingDirectory = "/etc" } == .unusableWorkspacePath("/etc"))
        #expect(try refused {
            $0.mounts = [.init(hostPath: "/var/run/docker.sock", containerPath: "/s", access: .readWrite, role: .additionalPath)]
        } == .dockerSocketDenied)
        #expect(try refused {
            $0.mounts = [.init(hostPath: "/etc", containerPath: "/host-etc", access: .readWrite, role: .additionalPath)]
        } == .forbiddenMount("/etc"))
        #expect(try refused { $0.kind = .dockerContainer } == .unsupportedEnvironment("docker_container"))
        // A Compose service is planned under the same refusals.
        #expect(try refused { $0.kind = .dockerCompose; $0.privileged = true } == .privilegedDenied)
        #expect(try refused { $0.kind = .dockerCompose; $0.networkMode = "host" } == .hostNetworkDenied)
        #expect(try refused {
            $0.kind = .dockerCompose
            $0.mounts = [.init(hostPath: "/var/run/docker.sock", containerPath: "/s", access: .readWrite, role: .additionalPath)]
        } == .dockerSocketDenied)
        #expect(try refused {
            $0.kind = .dockerCompose
            $0.mounts = [.init(hostPath: "/etc", containerPath: "/host-etc", access: .readWrite, role: .additionalPath)]
        } == .forbiddenMount("/etc"))
        #expect(try refused { $0.kind = .dockerCompose; $0.containerWorkingDirectory = "/etc" } == .unusableWorkspacePath("/etc"))
    }

    // MARK: - Variables and prompt

    @Test("The project's variables go into the container the app makes, and not to the workspace tool")
    func projectVariables() throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path))
        let environment = try definition(project)
        let variables = DockerWorkspaceMCPProjection.environmentVariables(
            task: task, environment: environment, currentDirectory: project.path, runID: nil
        )
        #expect(!variables.values.contains { $0.contains("PROJECT_HOME") })
        #expect(variables["ASTRA_WORKSPACE_DOCKER_WORKDIR"] == "/srv/fixture")
        #expect(variables["ASTRA_WORKSPACE_DOCKER_CONTAINER"] == DockerWorkspaceMCPProjection.containerName(taskID: task.id))

        let planned = try DockerExecutionPlanner.plan(
            base: base(project.path), environment: environment, task: task, runID: UUID()
        ).get()
        let container = try #require(WorkspaceContainerSpecification(
            environment: planned.executionEnvironment, currentDirectory: project.path, taskID: task.id
        ))
        #expect(container.configuration.projectEnvironment == environment.containerVariables)
        #expect(container.configuration.workdir == "/srv/fixture" && container.setupDirectory == "/srv/fixture")
        #expect(container.volumes.map(\.containerPath) == ["/srv/fixture/.venv", "/var/cache/fixture"])
    }

    @Test("The prompt names the real path and what the container lacks")
    func prompt() throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        var environment = try definition(project)
        environment.leftOutItems = [.init(item: "Privileged mode", reason: "No.")]
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path))
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment)
        let text = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: project.path)).text

        #expect(text.contains("Container working directory: /srv/fixture\n"))
        // The container's own packages are in a volume, not the Mac's folder.
        #expect(!text.contains("host-created virtual environments"))
        #expect(text.contains("not the Mac's: /srv/fixture/.venv, /var/cache/fixture"))
        func told(_ environment: WorkspaceExecutionEnvironment) -> String {
            AgentRuntimeRunEnvironmentContext(taskSnapshot: environment, runSnapshot: environment).appendingContainerGuidance(to: "Run")
        }
        #expect(told(environment).contains("ASTRA runs the project's container setup commands"))
        #expect(text.contains("not applied by ASTRA: Privileged mode."))
        #expect(!text.contains("/workspace/"))

        // Beside a credential nobody said yes to, nothing of the project's ran, and the agent is given the setup to run.
        environment.setCredentialProjections([.gcpADC()])
        let beside = told(environment)
        #expect(beside.contains("ASTRA did not run the container setup and start commands saved with this task"))
        #expect(beside.contains("Its setup is: `echo created > .venv/created"))
        #expect(!beside.contains("ASTRA runs the project's container setup commands"))
    }

    // MARK: - Environments saved before this

    /// As an earlier version wrote it, key by key.
    private func julySnapshot(_ folder: String) -> String {
        """
        {"allowCredentialEnvironment":false,"containerWorkingDirectory":"/workspace","displayName":"App Image",\
        "environmentKeyAllowlist":[],"id":"image:astra-app:latest","image":"astra-app:latest",\
        "imageDigest":"sha256:july","kind":"docker_image","mounts":[],"networkMode":"bridge",\
        "privileged":false,"sourcePath":"\(folder)","version":1}
        """
    }

    @Test("A snapshot saved in July decodes, keeps its signature and plans as it did")
    func julySnapshotPlansAsBefore() throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let json = julySnapshot(project.path)
        let environment = ExecutionEnvironmentStore.decode(json)
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path))
        let runID = UUID()

        #expect(environment.kind == .dockerImage)
        #expect(environment.buildTarget == nil && environment.buildContextPath == nil && environment.buildArguments == nil)
        #expect(environment.namedVolumes == nil && environment.containerVariables == nil)
        #expect(environment.setupCommands == nil && environment.leftOutItems == nil)
        // Saving it again adds nothing.
        let saved = try JSONSerialization.jsonObject(with: Data(try #require(ExecutionEnvironmentStore.encode(environment)).utf8))
        let original = try JSONSerialization.jsonObject(with: Data(json.utf8))
        #expect((saved as? NSDictionary) == (original as? NSDictionary))
        // The launch signature decides whether a provider session is reused.
        #expect(environment.signatureFingerprint == [
            "v=1", "id=image:astra-app:latest", "kind=docker_image", "source=\(project.path)", "image=astra-app:latest",
            "digest=sha256:july", "dockerfile=", "compose=", "service=", "container=", "exe=", "provider=host",
            "workdir=/workspace", "mounts=", "env=", "network=bridge", "user=", "privileged=false",
            "credentials=false", "credential_projections=", "config="
        ].joined(separator: "\u{1f}"))

        let planned = try DockerExecutionPlanner.plan(
            base: base(project.path), environment: environment, task: task, runID: runID
        ).get()
        let checkout = planned.executionEnvironment.mounts.filter { $0.role == .workspace }
        #expect(checkout.map(\.containerPath) == ["/workspace"])
        #expect(checkout.map(\.access) == [.readWrite])
        #expect(planned.commandPlannedFields["container_workdir"] == "/workspace")
        let variables = DockerWorkspaceMCPProjection.environmentVariables(
            task: task, environment: environment, currentDirectory: project.path, runID: runID
        )
        #expect(variables["ASTRA_WORKSPACE_DOCKER_IMAGE"] == "astra-app:latest")
        #expect(DockerImageBuildRequest(environment: environment) == nil)

        // The prompt is the same one, with nothing about a definition.
        task.executionEnvironmentSnapshotJSON = json
        let text = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: project.path)).text
        #expect(text.contains("such as `/workspace/.venv`"))
        #expect(!text.contains("container definition"))
    }
}

/// Where a plain Dockerfile's checkout goes, asked of the built image.
@Suite("Docker image workspace path")
struct DockerImageWorkspacePathTests {
    private actor FakeDocker: BinaryRunner {
        let inspected: RunResult
        let listed: RunResult
        private(set) var listings: [[String]] = []

        init(inspected: RunResult, listed: RunResult) {
            self.inspected = inspected
            self.listed = listed
        }

        nonisolated func run(
            path: String, args: [String], timeout: TimeInterval, environment: [String: String]?
        ) async -> RunResult {
            await answer(args)
        }

        private func answer(_ args: [String]) -> RunResult {
            if args.first == "image" { return inspected }
            if args.first == "run" {
                listings.append(args)
                return listed
            }
            return .exited(code: 0, stdout: "default\tunix:///var/run/docker.sock\n", stderr: "")
        }
    }

    private func ask(
        workdir: String?, listing: Int32, error: String = "", imageID: String = "sha256:\(UUID().uuidString)"
    ) async -> (DockerImageWorkspace?, [[String]]) {
        // An image that names no working directory has no such key at all.
        let config = workdir.map { #"{"Cmd":["sh"],"WorkingDir":"\#($0)"}"# } ?? #"{"Cmd":["sh"]}"#
        let docker = FakeDocker(
            inspected: .exited(code: 0, stdout: "\(imageID)\t\(config)\n", stderr: ""),
            listed: .exited(code: listing, stdout: "", stderr: error)
        )
        let service = DockerImageWorkspacePathService(
            runner: docker, environment: [:], resolveDockerRuntime: { _ in
                DockerRuntimeResolution(executablePath: "/usr/bin/docker", environment: ["DOCKER_HOST": "unix:///var/run/docker.sock"])
            }
        )
        return (await service.workspace(inImage: "astra-app:def-0123456789abcdef"), await docker.listings)
    }

    @Test("An empty working directory takes the checkout; one with files keeps them")
    func emptyOrOccupied() async {
        let imageID = "sha256:\(UUID().uuidString)"
        let empty = await ask(workdir: "/srv/app", listing: 0, imageID: imageID)
        #expect(empty.0 == .folder("/srv/app"))
        // By ID: the name can move to another image between the two questions.
        #expect(empty.1 == [DockerImageWorkspacePathService.emptyFolderArguments(image: imageID, folder: "/srv/app")])
        #expect(await ask(workdir: "/srv/app", listing: 1).0 == .folder("/workspace"))
        #expect(await ask(workdir: "/srv/app", listing: 2).0 == .folder("/workspace"))
    }

    @Test("An image with no usable working directory is asked about none of them", arguments: [nil, "", "/", "/etc/app"])
    func noUsableWorkingDirectory(workdir: String?) async {
        let answer = await ask(workdir: workdir, listing: 1)
        #expect(answer.0 == .folder("/workspace"))
        #expect(answer.1.map(\.last) == [""])
    }

    @Test("An image without a shell says so, whichever way Docker reports it")
    func noShell() async {
        #expect(await ask(workdir: "/srv/app", listing: 127).0 == .noShell)
        let podman = "Error: crun: executable file `sh` not found in $PATH: No such file or directory"
        #expect(await ask(workdir: "", listing: 125, error: podman).0 == .noShell)
    }

    @Test("When Docker itself fails there is no answer, so the environment is not offered yet")
    func dockerFailure() async {
        #expect(await ask(workdir: "/srv/app", listing: 125).0 == nil)
        #expect(await ask(workdir: "/srv/app", listing: 137).0 == nil)
    }
}
