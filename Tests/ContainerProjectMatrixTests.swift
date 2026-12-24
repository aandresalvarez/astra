import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import WorkspaceToolSupport

/// The dev container build tool for the matrix: the one the person running it
/// names, or the one that is installed.
private let matrixFeatureTool: String? = {
    let named = ProcessInfo.processInfo.environment["ASTRA_DEVCONTAINER_TOOL"] ?? ""
    return named.isEmpty ? DevContainerBuildTool.locate() : named
}()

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
        try await prepare(
            await DockerWorkspaceDiscoveryService.candidates(primaryPath: folder, additionalPaths: [], compose: ComposeProjectReader()),
            builder: DockerImageBuildService()
        )
    }

    /// The same for a definition with features, on a Mac with the dev container
    /// build tool at `tool`, or on one without it.
    private func prepare(_ folder: String, featureTool tool: String?) async throws -> WorkspaceExecutionEnvironment {
        let candidates = ContainerDefinitionResolver.definitions(folder: folder, title: "Matrix", featureTool: tool != nil).map {
            DockerWorkspaceCandidate(environment: $0.environment, isRunnable: false, issue: $0.issue)
        }
        return try await prepare(candidates, builder: DockerImageBuildService(featureTool: { _ in tool }))
    }

    private func prepare(
        _ candidates: [DockerWorkspaceCandidate], builder: DockerImageBuildService
    ) async throws -> WorkspaceExecutionEnvironment {
        let found = try #require(candidates.first)
        guard found.environment.image != nil else { throw Failure(description: found.issue ?? "not runnable") }
        if let build = DockerImageBuildRequest(environment: found.environment) { _ = try await builder.buildImage(build).get() }
        let workspace = Workspace(name: "Matrix", primaryPath: try #require(found.environment.sourcePath))
        let request = try #require(
            try WorkspaceContainerPreparer.request(for: found.environment, workspace: workspace, task: nil)?.get()
        )
        var environment = found.environment
        switch await ContainerImagePathSettlement().settle(request.specification, report: { _ in }) {
        case .found(let imageID, let path):
            environment.imageDigest = imageID
            if environment.kind == .dockerfile { environment.containerWorkingDirectory = path }
        case .failed(let problem): throw problem
        case .noDocker: throw Failure(description: "Docker on this Mac did not answer")
        }
        return environment
    }

    /// Runs one command the way a run does: the app prepares the container, the
    /// workspace tool runs the command in it, and the app stops it.
    private func run(
        _ command: String,
        in environment: WorkspaceExecutionEnvironment,
        folder: String,
        additionalPaths: [String] = [],
        task: AgentTask? = nil
    ) async throws -> (output: String, container: [String: Any]) {
        let workspace = Workspace(name: "Matrix", primaryPath: folder, additionalPaths: additionalPaths)
        let task = task ?? AgentTask(title: "Matrix", goal: "Matrix", workspace: workspace)
        let base = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/host/claude", arguments: [], currentDirectory: folder,
            environment: [:], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
            commandPlannedFields: [:]
        )
        let planned = try DockerExecutionPlanner.plan(base: base, environment: environment, task: task, runID: UUID()).get()

        let runner = ProcessBinaryRunner()
        let resolved = try #require(DockerRuntimeResolver.resolve())
        guard case .local(let context) = await DockerContextProbe.resolve(runner: runner, dockerRuntime: resolved) else {
            throw Failure(description: "Docker on this Mac did not answer")
        }
        let docker = context.pinning(resolved)
        // Labels of its own, so the script finds what the matrix made and no
        // app sweeps it.
        let specification = try #require(WorkspaceContainerSpecification(
            environment: planned.executionEnvironment, currentDirectory: folder, taskID: task.id, app: Self.app
        ))
        try await WorkspaceContainerService().prepare(specification, docker: docker) { _ in }.get()

        var variables = DockerWorkspaceMCPProjection.environmentVariables(
            task: task, environment: environment, currentDirectory: folder, runID: UUID(),
            dockerRuntime: resolved, localDockerEndpoint: context.localEndpoint
        )
        // The tool is told the name this copy of ASTRA uses; here it is the matrix's.
        #expect(variables["ASTRA_WORKSPACE_DOCKER_CONTAINER"] == DockerWorkspaceMCPProjection.containerName(taskID: task.id))
        variables["ASTRA_WORKSPACE_DOCKER_CONTAINER"] = specification.containerName
        let configuration = try WorkspaceToolConfiguration.fromEnvironment(variables)
        let result = DockerWorkspaceCommandExecutor(configuration: configuration).run(command: command, timeoutSeconds: 60)
        let relayed = try await runThroughTheCommandLine("pwd; ls -A | sort; id -u; echo $PATH", configuration: configuration, folder: folder)
        let inspected = await runner.run(
            path: docker.executablePath, args: ["inspect", configuration.containerName], timeout: 10, environment: docker.environment
        )
        let stopped = await DockerWorkspaceContainerStop().stop(
            containerName: configuration.containerName, dockerRuntime: resolved, localEndpoint: context.localEndpoint
        )
        #expect(stopped == .stopped)
        #expect(relayed.command == relayed.tool, "the command line and the tool answer the same")
        guard result.exitCode == 0 else { throw Failure(description: "\(result.exitCode): \(result.stdout)\(result.stderr)") }
        let containers = try JSONSerialization.jsonObject(with: Data(inspected.stdout.utf8)) as? [[String: Any]]
        return (result.stdout, try #require(containers?.first))
    }

    /// The same command by both ways in: ASTRA's tool, and `astra-workspace`
    /// typed in a provider's shell, whose request ASTRA answers.
    private func runThroughTheCommandLine(
        _ command: String, configuration: WorkspaceToolConfiguration, folder: String
    ) async throws -> (command: String, tool: String) {
        let tool = DockerWorkspaceCommandExecutor(configuration: configuration).run(command: command, timeoutSeconds: 60)
        let helper = try BuiltProductLocator.requiredExecutablePath(named: "astra-workspace")
        let relay = try #require(WorkspaceCommandRelayBroker(configuration: configuration, helperPath: helper, provider: getpid()))
        defer { relay.stop() }
        let typed = await ProcessBinaryRunner().run(
            path: "/bin/sh", args: ["-c", "cd \"$1\" && exec astra-workspace exec -- \"$2\" </dev/null", "sh", folder, command], timeout: 90,
            environment: relay.environment(addedTo: [:], toolsPath: (helper as NSString).deletingLastPathComponent)
        )
        return ("\(typed.exitCode ?? -1)\n\(typed.stdout)", "\(tool.exitCode)\n\(tool.stdout)")
    }

    private static let app = "matrix"

    /// What Docker itself says, for what the tool's answer cannot show.
    private func docker(_ arguments: String...) async throws -> String {
        let resolved = try #require(DockerRuntimeResolver.resolve())
        let result = await ProcessBinaryRunner().run(
            path: resolved.executablePath, args: arguments, timeout: 30, environment: resolved.environment
        )
        guard result.isSuccess else { throw Failure(description: "docker \(arguments.joined(separator: " ")): \(result.stderr)") }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Everything Docker holds for one task: containers, then networks.
    private func everything(of task: AgentTask) async throws -> [String] {
        let label = "label=\(WorkspaceContainerSpecification.Label.task)=\(task.id.uuidString)"
        let containers = try await docker("ps", "-a", "--filter", label, "--format", "{{.Names}} {{.State}}")
        let networks = try await docker("network", "ls", "--filter", label, "--format", "{{.Name}}")
        return (containers.split(separator: "\n") + networks.split(separator: "\n")).map(String.init).sorted()
    }

    /// Asks a Redis for an answer by its service name, as the project's code
    /// would reach its database. A service nobody waits for may still be starting.
    private static let ask = """
    ask() { for i in 1 2 3 4 5 6 7 8 9 10; do \
    printf 'PING\\r\\nQUIT\\r\\n' | nc -w 2 "$1" 6379 2>/dev/null | grep -q PONG && { echo "$1 answered"; return; }; sleep 1; done; \
    echo "$1 silent"; }
    """

    @Test("F1: a public image is downloaded when it is missing, and runs as it is")
    func publicImage() async throws {
        let project = try ContainerProjectFixture(files: ["marker.txt": "workspace-ok\n"])
        defer { project.remove() }
        let environment = WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Public", image: "python:3.12-slim")
        let output = try await run("python --version; cat marker.txt; echo hi > written", in: environment, folder: project.path).output
        #expect(output.hasPrefix("Python 3.12") && output.hasSuffix("workspace-ok\n"))
        #expect(try String(contentsOf: project.url("written"), encoding: .utf8) == "hi\n")
    }

    @Test("F4 to F6: what the image was built to do does not matter", arguments: [
        ("application entry point", "ENTRYPOINT [\"/bin/echo\", \"i-am-an-application\"]", "echo shell-$((40+2))", "shell-42\n"),
        ("no sleep", "RUN rm -f /bin/sleep", "command -v sleep || echo none", "none\n"),
        ("not root", "RUN adduser -D -u 1234 app\nUSER app", "id -u; echo ok > made; cat made", "1234\nok\n"),
        ("tools elsewhere", "ENV PATH=/opt/tooling/bin:$PATH\nRUN mkdir -p /opt/tooling/bin && ln -s /bin/true /opt/tooling/bin/mytool",
         "command -v mytool", "/opt/tooling/bin/mytool\n")
    ])
    func anyImage(_ name: String, lines: String, command: String, expected: String) async throws {
        let project = try ContainerProjectFixture(files: ["Dockerfile": "FROM alpine:3.20\n\(lines)\n"])
        defer { project.remove() }
        #expect(try await run(command, in: try await prepare(project.path), folder: project.path).output == expected, "\(name)")
    }

    @Test("F5: an image with no shell is refused in plain words")
    func noShell() async throws {
        let project = try ContainerProjectFixture(files: ["Dockerfile": "FROM scratch\nCOPY marker /marker\n", "marker": "x"])
        defer { project.remove() }
        await #expect { _ = try await self.run("ls", in: try await self.prepare(project.path), folder: project.path) } throws: {
            "\($0) \($0.localizedDescription)".contains("shell")
        }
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

    @Test("F8: the second message finds the first one's packages and no second setup; another task sets up its own container")
    func devContainerTwoRuns() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        // As a person's own macOS packages would be.
        try project.write("from the Mac\n", to: ".venv/marker")
        let environment = try await prepare(project.path)
        let task = AgentTask(title: "Matrix", goal: "Matrix", workspace: Workspace(name: "Matrix", primaryPath: project.path))

        // Setup leaves a file of its own in the container, outside the volumes.
        let first = try await run(
            "id -un; ls .venv; echo kept > .venv/kept; echo tmp > /tmp/kept; echo mine >> .venv/created",
            in: environment, folder: project.path, task: task
        )
        #expect(first.output == "dev\ncreated\n")
        // A second setup would write the file again.
        let second = try await run("cat .venv/kept /tmp/kept .venv/created", in: environment, folder: project.path, task: task)
        #expect(second.output == "kept\ntmp\ncreated\nmine\n")
        #expect(second.container["Id"] as? String == first.container["Id"] as? String)

        // Another task of the same checkout: a container of its own, set up
        // for itself, with the packages the volume kept.
        let other = try await run("cat .venv/kept .venv/created; ls /tmp", in: environment, folder: project.path)
        #expect(other.output == "kept\ncreated\n")
        #expect(other.container["Id"] as? String != first.container["Id"] as? String)

        #expect(try FileManager.default.contentsOfDirectory(atPath: project.url(".venv").path) == ["marker"])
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
        #expect(binds.allSatisfy { $0.contains(project.root.lastPathComponent) || $0.contains("/astra/") || $0.hasPrefix("astra-") }, "\(binds)")
    }

    @Test("F10 without the tool: the image runs as it is, and the feature's command is missing and reported")
    func featuresWithoutTheTool() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let environment = try await prepare(project.path, featureTool: nil)
        #expect(environment.image == "alpine:3.20")
        #expect(environment.leftOutItems?.map(\.item) == ["Features ghcr.io/devcontainers/feature-starter/hello:1"])
        let output = try await run("pwd; command -v hello || echo no-hello", in: environment, folder: project.path).output
        #expect(output == "/work\nno-hello\n")
    }

    @Test(
        "F10 with the tool: the tool builds the image, ASTRA runs the container, and the feature's command works",
        .enabled(if: matrixFeatureTool != nil, "The dev container build tool is not installed. Name it in ASTRA_DEVCONTAINER_TOOL.")
    )
    func featuresWithTheTool() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let environment = try await prepare(project.path, featureTool: matrixFeatureTool)
        #expect(environment.featureBuild != nil && environment.leftOutItems == nil)
        #expect(ContainerDefinitionFingerprint.isDefinitionTag(String(environment.image?.split(separator: ":").last ?? "")))

        let result = try await run("pwd; hello", in: environment, folder: project.path)
        #expect(result.output.hasPrefix("/work\n") && result.output.contains("Hello from a feature"), "\(result.output)")
        // The container is ASTRA's own, made the way it makes any other.
        let host = try #require(result.container["HostConfig"] as? [String: Any])
        #expect(host["Privileged"] as? Bool == false)
        #expect(host["NetworkMode"] as? String == "bridge")
        let labels = (result.container["Config"] as? [String: Any])?["Labels"] as? [String: String]
        #expect(labels?[WorkspaceContainerSpecification.Label.app] == Self.app)
        // The tool wrote nothing into the project.
        #expect(try FileManager.default.contentsOfDirectory(atPath: project.url(".devcontainer").path) == ["devcontainer.json"])
    }

    @Test("F11: the app reaches its database by name on a network of the task's own, and all of it goes with the task")
    func composeDatabase() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        #expect(environment.kind == .dockerCompose)
        #expect(environment.companionServices?.map(\.name) == ["db"])
        let task = AgentTask(title: "Matrix", goal: "Matrix", workspace: Workspace(name: "Matrix", primaryPath: project.path))
        let name = DockerWorkspaceMCPProjection.containerName(taskID: task.id, app: Self.app)

        // Built at the stage and with the argument the service names; the
        // variable file inside the folder was read; the database answers.
        let first = try await run(
            "\(Self.ask); cat /greeting; pwd; echo $DATABASE_HOST $FROM_FILE; ask db; ask mail; echo hi > written.txt",
            in: environment, folder: project.path, task: task
        )
        #expect(first.output == "hello\n/srv/app\ndb from-app-env\ndb answered\nmail silent\n")
        #expect(try String(contentsOf: project.url("written.txt"), encoding: .utf8) == "hi\n")

        // Both are ordinary containers on the task's network: no port on this
        // Mac, no folder of this Mac for the database.
        let host = try #require(first.container["HostConfig"] as? [String: Any])
        #expect(host["NetworkMode"] as? String == "\(name)-net")
        #expect(host["Privileged"] as? Bool == false)
        #expect((host["PortBindings"] as? [String: Any] ?? [:]).isEmpty)
        let database = try await docker(
            "inspect", "--format",
            "{{.HostConfig.NetworkMode}} {{.HostConfig.Privileged}} {{len .HostConfig.PortBindings}} {{len .HostConfig.Binds}} "
                + "{{range .Mounts}}{{.Type}}:{{.Destination}} {{end}}{{.Config.Cmd}}",
            "\(name).db"
        )
        #expect(database == "\(name)-net false 0 0 volume:/data [redis-server --save  --appendonly no]")
        // After the run both are stopped and still there. The network is
        // given back: a task that waits for its next message holds none.
        #expect(try await everything(of: task) == ["\(name) exited", "\(name).db exited"])
        let made = try await docker("inspect", "--format", "{{.Id}}", "\(name).db")

        // The next message starts the same two again, on a network made for it.
        let second = try await run("\(Self.ask); ask db", in: environment, folder: project.path, task: task)
        #expect(second.output == "db answered\n")
        #expect(second.container["Id"] as? String == first.container["Id"] as? String)
        #expect(try await docker("inspect", "--format", "{{.Id}}", "\(name).db") == made)

        // Deleting the task takes both containers and the network.
        await WorkspaceContainerCleanup(app: Self.app).removing([name], force: true)
        #expect(try await everything(of: task).isEmpty)
    }

    /// Docker's client fills a variable named without a value from its own
    /// environment, which comes from this Mac. This Mac has a value here.
    @Test("A variable passed through by name never brings this Mac's value into a container, and takes the image's away")
    func passedThroughVariables() async throws {
        let marker = "ASTRA_MATRIX_MARKER", secret = "value-of-this-mac"
        // The second is one that Docker's client keeps for itself.
        let names = [marker, "DOCKER_CLI_HINTS"]
        let before = names.map { ProcessInfo.processInfo.environment[$0] }
        for name in names { setenv(name, secret, 1) }
        defer { for (name, value) in zip(names, before) { if let value { setenv(name, value, 1) } else { unsetenv(name) } } }
        let resolved = try #require(DockerRuntimeResolver.resolve())
        #expect(resolved.environment[marker] == secret)
        let project = try ContainerProjectFixture(files: [
            "Dockerfile": "FROM alpine:3.20\nENV \(marker)=value-of-the-image\n",
            "compose.yaml": """
            services:
              app:
                build: .
                volumes: [".:/srv/app"]
                environment: [\(marker), DOCKER_HOST, DOCKER_CLI_HINTS, HTTPS_PROXY, https_proxy, KEPT=yes]
                depends_on: [db]
              db:
                image: redis:7-alpine
                environment: [\(marker), DOCKER_HOST, DOCKER_CLI_HINTS]
            """
        ])
        defer { project.remove() }
        let environment = try await prepare(project.path)
        #expect(environment.unsetContainerVariables?.contains(marker) == true)
        let task = AgentTask(title: "Matrix", goal: "Matrix", workspace: Workspace(name: "Matrix", primaryPath: project.path))
        let name = DockerWorkspaceMCPProjection.containerName(taskID: task.id, app: Self.app)
        let show = "echo ${\(marker)-unset} $KEPT; env | grep -c \(secret) || true"
        // Made, and started again for the next message.
        for _ in 1...2 {
            let app = try await run(show, in: environment, folder: project.path, task: task)
            #expect(app.output == "unset yes\n0\n")
            #expect(!"\(app.container)".contains(secret))
        }
        // Docker notes a name it was told to leave unset, without a value.
        let database = try await docker("inspect", "\(name).db")
        #expect(database.contains("\"\(marker)\"") && !database.contains(secret) && !database.contains("DOCKER_CLI_HINTS"))

        // A provider inside the container is started by `docker run`. Docker's
        // settings file has a proxy, which its client gives to a container.
        guard case .local(let context) = await DockerContextProbe.resolve(runner: ProcessBinaryRunner(), dockerRuntime: resolved) else {
            throw Failure(description: "Docker on this Mac did not answer")
        }
        let settings = try ContainerProjectFixture(files: [
            "config.json": #"{"proxies":{"default":{"httpsProxy":"http://\#(secret):1"}}}"#
        ])
        defer { settings.remove() }
        let pinned = context.pinning(resolved)
        let withProxy = DockerRuntimeResolution(
            executablePath: pinned.executablePath, environment: pinned.environment.merging(["DOCKER_CONFIG": settings.path]) { $1 }
        )
        var inside = environment
        inside.providerPlacement = .container
        inside.runtimeExecutablePath = "/bin/sh"
        let plan = try DockerExecutionPlanner.plan(
            base: AgentRuntimeProcessLaunchPlan(
                runtime: .claudeCode, executablePath: "/host/claude", arguments: ["-c", show], currentDirectory: project.path,
                environment: [marker: secret], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false,
                commandPlannedFields: [:]
            ),
            environment: inside, task: task, runID: UUID(), dockerRuntime: withProxy
        ).get()
        #expect(plan.arguments.first == "run" && plan.arguments.contains(["--env", marker]))
        let provider = await ProcessBinaryRunner().run(
            path: plan.executablePath, args: plan.arguments, timeout: 60, environment: plan.environment
        )
        #expect(provider.stdout == "unset\n0\n", "\(provider.stdout)\(provider.stderr)")

        await WorkspaceContainerCleanup(app: Self.app).removing([name], force: true)
        #expect(try await everything(of: task).isEmpty)
    }

    @Test("A Compose file cannot bring in a file from outside the workspace folder, however it asks")
    func composeReadsOnlyTheFolder() async throws {
        let outside = try ContainerProjectFixture(files: [
            ".env": "TOKEN=a-secret\n", "other.yaml": "services: {ext: {image: alpine, environment: {T: a-secret}}}\n"
        ])
        let project = try ContainerProjectFixture(files: [
            "part.yaml": "services: {db: {image: alpine, environment: {T: \"${TOKEN}\"}}}\n",
            "own.env": "TOKEN=our-own\n", "sub/part.yaml": "services: {db: {image: alpine, environment: {T: \"${TOKEN}\"}}}\n"
        ])
        defer { project.remove(); outside.remove() }
        try FileManager.default.createSymbolicLink(atPath: project.url("sub/.env").path, withDestinationPath: outside.url(".env").path)
        func read(_ text: String) async throws -> Result<ComposeProject, ComposeReadFailure> {
            try project.write(text, to: "compose.yaml")
            return await ComposeProjectReader().project(files: [project.url("compose.yaml").path], folder: project.path)
        }
        for text in [
            "include: [{path: part.yaml, env_file: \(outside.path)/.env}]\n",
            "include: [{path: part.yaml, project_directory: \(outside.path)}]\n",
            "include: [sub/part.yaml]\n",
            "\"\\x69nclude\": [{path: part.yaml, env_file: \(outside.path)/.env}]\n",
            "services: {app: {extends: {file: \(outside.path)/other.yaml, service: ext}}}\n"
        ] {
            guard case .failure(.outsideFolder) = try await read(text) else { Issue.record("read: \(text)"); continue }
        }
        // One of the project's own is read as Compose means it.
        let own = try await read("include: [{path: part.yaml, env_file: own.env}]\n").get()
        #expect(own.services["db"]?.environment["T"] == "our-own")
    }

    @Test("F13: a dev container that names a Compose service works in it, beside the services it asks to run")
    func devContainerCompose() async throws {
        let project = try ContainerProjectFixture("F13-dev-container-compose")
        defer { project.remove() }
        let environment = try await prepare(project.path)
        #expect(environment.kind == .devcontainer)
        let task = AgentTask(title: "Matrix", goal: "Matrix", workspace: Workspace(name: "Matrix", primaryPath: project.path))
        let name = DockerWorkspaceMCPProjection.containerName(taskID: task.id, app: Self.app)

        // The service's path and variable, the dev container's variable and
        // its setup, and both services by name.
        let result = try await run(
            "\(Self.ask); pwd; echo $MODE $DATABASE_URL; cat /tmp/created; ask db; ask cache; ask unused; ls .devcontainer",
            in: environment, folder: project.path, task: task
        )
        #expect(result.output == """
        /workspaces/project
        development redis://db:6379
        created
        db answered
        cache answered
        unused silent
        compose.yaml
        devcontainer.json

        """)
        #expect(try await everything(of: task) == ["\(name) exited", "\(name).cache exited", "\(name).db exited"])

        await WorkspaceContainerCleanup(app: Self.app).removing([name], force: true)
        #expect(try await everything(of: task).isEmpty)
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

    @Test("F15: a worktree takes the place of its checkout, with packages of its own")
    func worktree() async throws {
        let fixture = try TaskWorktreeResourceScopeTests.WorktreeFixture(worktrees: ["wt-a"])
        defer { fixture.remove() }
        try #"""
        { "image": "alpine:3.20", "workspaceFolder": "/srv/repo", "mounts": ["source=packages,target=/srv/repo/packages,type=volume"],
          "postCreateCommand": "cat which.txt > packages/made-for" }
        """#.write(to: fixture.checkout.appendingPathComponent(".devcontainer.json"), atomically: true, encoding: .utf8)
        try "from the worktree\n".write(toFile: fixture.path("wt-a/which.txt"), atomically: true, encoding: .utf8)
        try "from the checkout\n".write(to: fixture.checkout.appendingPathComponent("which.txt"), atomically: true, encoding: .utf8)
        let environment = try await prepare(fixture.checkout.path)
        let task = fixture.task("A", pinnedTo: "wt-a", in: fixture.workspace(additionalPaths: [fixture.checkout.path]))
        for _ in 1...2 {
            let output = try await run("pwd; cat which.txt packages/made-for", in: environment, folder: fixture.path("wt-a"), task: task).output
            #expect(output == "/srv/repo\nfrom the worktree\nfrom the worktree\n")
        }
        let checkout = try await run("cat packages/made-for", in: environment, folder: fixture.checkout.path).output
        #expect(checkout == "from the checkout\n")
    }
}
