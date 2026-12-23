import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// What ASTRA reads from a project's Compose file. Compose itself is asked
/// what the file means; these tests give its recorded answers. The fixture
/// names are those of `docs/specs/2026-12-18-project-container-environments.md`.
@Suite("Compose definition resolver")
struct ComposeDefinitionResolverTests {
    private func definitions(
        _ project: ContainerProjectFixture, compose: any ComposeProjectReading
    ) async -> [ResolvedContainerDefinition] {
        await ContainerDefinitionResolver.definitions(folder: project.path, title: "App", hostEnvironment: [:], compose: compose)
    }

    private func items(_ definition: ResolvedContainerDefinition) -> [String] {
        (definition.environment.leftOutItems ?? []).map(\.item)
    }

    private func reason(_ item: String, in definition: ResolvedContainerDefinition) -> String? {
        definition.environment.leftOutItems?.first { $0.item == item }?.reason
    }

    // MARK: - Fixtures

    @Test("F11: the service that builds from the folder is the workspace's, and its database starts beside it")
    func composeWithDatabase() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        let found = await definitions(project, compose: compose.reader)
        #expect(found.count == 1)
        let definition = try #require(found.first)
        let environment = definition.environment

        #expect(definition.issue == nil)
        #expect(environment.kind == .dockerCompose)
        #expect(environment.displayName == "App Compose")
        #expect(environment.composeFilePath == project.url("compose.yaml").path)
        #expect(environment.composeService == "app")
        #expect(environment.id.hasPrefix("compose:"))
        // Built as the service says, under a tag that holds the definition.
        #expect(environment.dockerfilePath == project.url("Dockerfile").path)
        #expect(environment.buildContextPath == project.path)
        #expect(environment.buildTarget == "development")
        #expect(environment.buildArguments == ["GREETING": "hello"])
        let image = try #require(environment.image)
        #expect(image.hasPrefix(DockerWorkspaceDiscoveryService.generatedImageName(for: project.path) + ":def-"))
        // Where the service itself mounts the folder.
        #expect(environment.containerWorkingDirectory == "/srv/app")
        #expect(environment.namedVolumes == [.init(name: "packages", containerPath: "/srv/app/node_modules")])
        // The last one is from the service's variable file, inside the folder.
        #expect(environment.containerVariables == ["DATABASE_HOST": "db", "DATABASE_PORT": "6379", "FROM_FILE": "from-app-env"])
        #expect(environment.setupCommands == nil)

        // Only the service it depends on, never the rest of the file.
        let database = try #require(environment.companionServices?.first)
        #expect(environment.companionServices?.map(\.name) == ["db"])
        #expect(database.image == "redis:7-alpine")
        #expect(database.command == ["redis-server", "--save", "", "--appendonly", "no"])
        #expect(database.entrypoint == nil)
        #expect(database.variables == ["DATABASE_NAME": "fixture"])
        #expect(database.volumePaths == ["/data"])
        #expect(database.healthCheck == .init(command: "'redis-cli' 'ping'", interval: 1, timeout: 3, retries: 20, startPeriod: nil))
        #expect(database.waitsUntilHealthy == true)

        #expect(items(definition) == [
            "Command `sh -c echo serving && sleep infinity`",
            "Published ports (8080:80)",
            "Service db: mount at /usr/local/etc/redis/init.conf",
            "Service db: published ports (6379:6379)"
        ])
        #expect(reason("Service db: mount at /usr/local/etc/redis/init.conf", in: definition)?.contains("only to the workspace's own service") == true)
    }

    @Test("F11: Compose is asked twice, first without opening any variable file, and never to fetch a remote part")
    func readsInTwoPasses() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        _ = await definitions(project, compose: compose.reader)

        let file = project.url("compose.yaml").path
        #expect(compose.calls == [
            ["compose", "-f", file, "config", "--format", "json", "--no-env-resolution"],
            ["compose", "-f", file, "config", "--format", "json"]
        ])
        for environment in compose.environments {
            #expect(environment["COMPOSE_EXPERIMENTAL_GIT_REMOTE"] == "false")
            #expect(environment["COMPOSE_EXPERIMENTAL_OCI_REMOTE"] == "false")
            // Compose fills `${NAME}` from what it is shown, so it is shown
            // where Docker is and who the person is, and none of their tokens.
            #expect(Set(environment.keys) == [
                "PATH", "HOME", "DOCKER_HOST", "COMPOSE_EXPERIMENTAL_GIT_REMOTE", "COMPOSE_EXPERIMENTAL_OCI_REMOTE"
            ])
        }
        // An override beside the file is read with it, as Compose would.
        try project.write("services: {}\n", to: "compose.override.yaml")
        #expect(ComposeDefinitionResolver.files(in: project.path) == [file, project.url("compose.override.yaml").path])
    }

    @Test("Compose is started so that it cannot open a file outside the workspace folder, whatever the project names")
    func readerIsHeldToTheFolder() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        let outside = try ContainerProjectFixture(files: ["secrets.env": "TOKEN=a-secret\n"])
        defer { project.remove(); outside.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        _ = await definitions(project, compose: compose.reader)
        // Both readings.
        #expect(compose.paths == ["/usr/bin/sandbox-exec", "/usr/bin/sandbox-exec"])

        // macOS's own answer, with `cat` in Docker's place: GitHub's runners
        // have no Docker, and the limit is not Compose's to keep.
        try FileManager.default.createSymbolicLink(
            atPath: project.url("linked.env").path, withDestinationPath: outside.url("secrets.env").path
        )
        func read(_ path: String) async -> RunResult {
            let command = ComposeReaderSandbox.command(
                docker: "/bin/cat", arguments: [path], folder: project.path, environment: ["HOME": outside.path]
            )
            return await ProcessBinaryRunner().run(path: command.path, args: command.arguments, timeout: 20, environment: [:])
        }
        // Compose lists the folders above the one it was started in.
        let listing = ComposeReaderSandbox.command(
            docker: "/bin/ls", arguments: [outside.path], folder: project.path, environment: ["HOME": outside.path]
        )
        #expect(await ProcessBinaryRunner().run(path: listing.path, args: listing.arguments, timeout: 20, environment: [:]).isSuccess)
        let own = await read(project.url("app.env").path)
        #expect(own.isSuccess && own.stdout.contains("from-app-env"))
        // Of the installed apps only Docker's own is open.
        #expect(ComposeReaderSandbox.installation(of: "/Applications/Docker.app/Contents/Resources/bin/docker") == "/Applications/Docker.app")
        #expect(ComposeReaderSandbox.installation(of: "/bin/cat") == "/bin/cat")
        try outside.write("KEY=a-secret\n", to: "Other.app/Contents/app.env")
        try outside.write("own", to: "Docker.app/Contents/plugin")
        let bundled = ComposeReaderSandbox.command(
            docker: outside.url("Docker.app/Contents/docker").path, arguments: [], folder: project.path, environment: ["HOME": outside.path]
        ).arguments.dropLast()
        func readBeside(_ path: String) async -> RunResult {
            await ProcessBinaryRunner().run(
                path: "/usr/bin/sandbox-exec", args: bundled + ["/usr/bin/head", "-c", "100", outside.url(path).path], timeout: 20, environment: [:]
            )
        }
        #expect(await readBeside("Docker.app/Contents/plugin").stdout == "own")
        #expect(await !readBeside("Other.app/Contents/app.env").isSuccess)

        // The same file by its other name, on the volume mounted inside `/System`.
        let secret = try #require(ExecutionSandbox.canonicalize(outside.url("secrets.env").path))
        let alias = "/System/Volumes/Data" + secret
        #expect(FileManager.default.isReadableFile(atPath: alias))
        for path in [secret, alias, project.url("linked.env").path, "/etc/hosts"] {
            let held = await read(path)
            #expect(!held.isSuccess && held.stdout.isEmpty && held.stderr.contains("Operation not permitted"), "\(path)")
        }
    }

    @Test("A project that names a file outside the folder is not offered, and the row says why")
    func fileOutsideTheFolder() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let refusing = RefusingCompose(words: "open /elsewhere/.env: operation not permitted")
        let found = await definitions(project, compose: refusing.reader)
        #expect(!found.contains { $0.isUsable && $0.environment.kind == .dockerCompose })
        #expect(found.contains { $0.issue?.contains("reads a file outside this workspace folder") == true })
    }

    @Test("One variable file outside the folder keeps every service's files closed, and each service says so")
    func variableFileOutside() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        let recorded = compose.structure
        compose.structure = recorded.replacingOccurrences(
            of: #""image": "redis:7-alpine","#, with: #""image": "redis:7-alpine", "env_file": [{"path": "/etc/db.env"}],"#
        )
        #expect(compose.structure != recorded)
        let found = try #require(await definitions(project, compose: compose.reader).first)

        // Compose opens every service's files or none, so it is not asked to.
        #expect(compose.calls.count == 1 && compose.calls[0].contains("--no-env-resolution"))
        #expect(found.isUsable)
        #expect(found.environment.containerVariables?["DATABASE_HOST"] == "db")
        #expect(found.environment.containerVariables?["FROM_FILE"] == nil)
        let reason = "A variable file of this project is outside this workspace folder, so ASTRA read none of them."
        #expect(self.reason("Variable files", in: found) == reason)
        #expect(self.reason("Service db: variable files", in: found) == reason)
    }

    @Test("A variable file inside the folder that Compose cannot open is the project's mistake, in Compose's words")
    func variableFileThatCannotBeRead() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        compose.variableFilesFailure = "env file app.env not found: no such file or directory"
        let found = await definitions(project, compose: compose.reader)

        // Not offered without the variables the project means it to have.
        #expect(found.contains { !$0.isUsable && $0.issue?.contains("env file app.env not found") == true })
        #expect(!found.contains { $0.isUsable && $0.environment.kind == .dockerCompose })
    }

    @Test("F11: the build is refused once any file of the definition has changed")
    func composeBuildFollowsItsFiles() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        let environment = try #require(await definitions(project, compose: compose.reader).first?.environment)
        let request = try #require(DockerImageBuildRequest(environment: environment))

        #expect(environment.definitionFiles == [project.url("compose.yaml").path, project.url("Dockerfile").path])
        #expect(request.dockerArguments == [
            "build", "-t", try #require(environment.image), "-f", project.url("Dockerfile").path,
            "--target", "development", "--build-arg", "GREETING=hello", project.path
        ])
        #expect(request.matchesItsDefinition)

        // A saved copy may have come with an imported workspace. The build
        // goes under the name the definition gives, and under no other.
        var renamed = request
        renamed.image = "python:3.12"
        #expect(!renamed.matchesItsDefinition)
        var emptied = request
        emptied.definitionFiles = []
        emptied.definitionFingerprint = ContainerDefinitionFingerprint.content([])
        #expect(!emptied.matchesItsDefinition)
        var retargeted = request
        retargeted.target = "production"
        #expect(!retargeted.matchesItsDefinition)
        // The name does not cover features, and a Compose definition has none built in.
        var featured = request
        featured.features = ExecutionEnvironmentFeatureBuild(features: #"{"ghcr.io/devcontainers/features/node:1":{}}"#)
        #expect(!featured.matchesItsDefinition)

        try project.write("FROM alpine:3.20\nRUN echo changed\n", to: "Dockerfile")
        #expect(!request.matchesItsDefinition)
    }

    @Test("F12: two services that mount the folder are both offered, each under its own name")
    func twoWorkspaceServices() async throws {
        let project = try ContainerProjectFixture("F12-compose-two-services")
        defer { project.remove() }
        let compose = try RecordedCompose("F12-compose-two-services", for: project)
        let found = await definitions(project, compose: compose.reader)

        #expect(found.map(\.isUsable) == [true, true])
        #expect(found.map(\.environment.displayName) == ["App Compose: web", "App Compose: worker"])
        #expect(found.map(\.environment.composeService) == ["web", "worker"])
        #expect(found.map(\.environment.containerWorkingDirectory) == ["/srv/web", "/srv/worker"])
        #expect(found.map(\.environment.image) == ["alpine:3.20", "alpine:3.20"])
        #expect(Set(found.map(\.environment.id)).count == 2)
        // Each brings the services it depends on, and only those.
        #expect(found.map { $0.environment.companionServices?.map(\.name) } == [nil, ["queue"]])
        // Nothing to read a second time: no service has a variable file.
        #expect(compose.calls.count == 1)
    }

    @Test("F13: a dev container that names a Compose service works in that service, with the ones it asks to run")
    func devContainerOverCompose() async throws {
        let project = try ContainerProjectFixture("F13-dev-container-compose")
        defer { project.remove() }
        let compose = try RecordedCompose("F13-dev-container-compose", for: project)
        let found = await definitions(project, compose: compose.reader)
        #expect(found.count == 1)
        let definition = try #require(found.first)
        let environment = definition.environment

        #expect(definition.issue == nil)
        #expect(environment.kind == .devcontainer)
        #expect(environment.displayName == "App Dev Container")
        #expect(environment.composeService == "app")
        #expect(environment.composeFilePath == project.url(".devcontainer/compose.yaml").path)
        #expect(environment.image == "alpine:3.20")
        #expect(environment.dockerfilePath == nil)
        // Where the service mounts the folder, which is also what the file says.
        #expect(environment.containerWorkingDirectory == "/workspaces/project")
        // The service's own variables, then the dev container's.
        #expect(environment.containerVariables == ["MODE": "development", "DATABASE_URL": "redis://db:6379"])
        #expect(environment.setupCommands?.map(\.phase) == [.create])
        // What `app` depends on, then what `runServices` adds. `unused` stays off.
        #expect(environment.companionServices?.map(\.name) == ["db", "cache"])
        #expect(environment.companionServices?.map(\.image) == ["redis:7-alpine", "redis:7-alpine"])
        #expect(items(definition).contains("Command `sleep infinity`"))
        #expect(environment.definitionFiles == [
            project.url(".devcontainer/devcontainer.json").path, project.url(".devcontainer/compose.yaml").path
        ])
        #expect(compose.calls.first == [
            "compose", "-f", project.url(".devcontainer/compose.yaml").path, "config", "--format", "json", "--no-env-resolution"
        ])
    }

    // MARK: - Boundary

    @Test("A service that asks for privileged mode, host networking or the Docker socket is not offered, and a dependency that does is left out")
    func boundary() async throws {
        let project = try ContainerProjectFixture("F11b-compose-boundary")
        defer { project.remove() }
        let compose = try RecordedCompose("F11b-compose-boundary", for: project)
        let found = await definitions(project, compose: compose.reader)

        // The one that can be used comes first.
        #expect(found.map(\.environment.composeService) == ["tools", "app"])
        #expect(found.map(\.isUsable) == [true, false])
        let (tools, app) = (try #require(found.first), try #require(found.last))

        #expect(app.issue == "The Compose service app asks for privileged mode, host networking and the Docker socket, "
            + "which ASTRA does not give a container. It cannot be this workspace's environment.")
        #expect(app.environment.image == nil)
        #expect(items(app) == ["Service app: privileged mode", "Service app: host networking", "Service app: the Docker socket"])

        // `agent` is not started; `cache` is, without the file of this Mac it asked for.
        #expect(tools.environment.companionServices?.map(\.name) == ["cache"])
        #expect(tools.environment.companionServices?.first?.volumePaths == nil)
        #expect(items(tools) == [
            "Mount at /host-etc", "Variable files", "Published ports (9000:9000)", "Service agent",
            "Service cache: mount at /etc/cache.conf"
        ])
        #expect(reason("Service agent", in: tools) == "It asks for privileged mode, added capabilities, security options and the Docker socket, "
            + "which ASTRA does not give a container, so ASTRA does not start it.")
        #expect(reason("Mount at /host-etc", in: tools)?.contains("outside the workspace") == true)
        // The variable file is outside the folder: it was never opened.
        #expect(compose.calls.count == 1)
        #expect(compose.calls.first?.contains("--no-env-resolution") == true)
        #expect(tools.environment.containerVariables == nil)
        // Nothing of what was asked reaches the plan.
        #expect(!tools.environment.privileged && tools.environment.networkMode != "host")
        #expect(tools.environment.mounts.isEmpty)
    }

    @Test("Each request beyond the boundary is recognised in a service, however the file spells it")
    func boundaryRequests() throws {
        func requests(_ json: String) throws -> [String] {
            let project = try #require(ComposeProject(json: Data(#"{"services":{"s":\#(json)}}"#.utf8)))
            return try #require(project.services["s"]).boundaryRequests
        }
        #expect(try requests(#"{"image":"a","privileged":true}"#) == ["privileged mode"])
        #expect(try requests(#"{"image":"a","privileged":false,"cap_add":[],"security_opt":[]}"#) == [])
        #expect(try requests(#"{"image":"a","cap_add":["SYS_ADMIN"]}"#) == ["added capabilities"])
        #expect(try requests(#"{"image":"a","security_opt":["apparmor=unconfined"]}"#) == ["security options"])
        #expect(try requests(#"{"image":"a","network_mode":"host"}"#) == ["host networking"])
        #expect(try requests(#"{"image":"a","pid":"host"}"#) == ["this Mac's own process namespaces"])
        #expect(try requests(#"{"image":"a","ipc":"host"}"#) == ["this Mac's own process namespaces"])
        #expect(try requests(#"{"image":"a","devices":[{"source":"/dev/fuse","target":"/dev/fuse"}]}"#) == ["devices"])
        #expect(try requests(
            #"{"image":"a","volumes":[{"type":"bind","source":"/run/host-services/docker.sock","target":"/var/run/docker.sock"}]}"#
        ) == ["the Docker socket"])
        // A named volume is the service's own.
        #expect(try requests(#"{"image":"a","volumes":[{"type":"volume","source":"data","target":"/data"}]}"#) == [])
        #expect(try requests(#"{"image":"a","userns_mode":"host"}"#) == ["this Mac's own process namespaces"])
        // The one security option that only takes away.
        #expect(try requests(#"{"image":"a","security_opt":["no-new-privileges:true"]}"#) == [])
        #expect(try requests(#"{"image":"a","security_opt":["no-new-privileges:true","seccomp=unconfined"]}"#) == ["security options"])
    }

    @Test("What a service asks for and does not get is named, and a health check turned off stays off")
    func settingsNotApplied() throws {
        func service(_ json: String) throws -> ComposeService {
            let project = try #require(ComposeProject(json: Data(#"{"services":{"s":\#(json)}}"#.utf8)))
            return try #require(project.services["s"])
        }
        // Another container's namespace is not this Mac's: not refused, not given, and said.
        let sharing = try service(#"{"image":"a","pid":"service:db","ipc":"shareable","deploy":{"replicas":2},"extra_hosts":["a=1.2.3.4"]}"#)
        #expect(sharing.boundaryRequests.isEmpty)
        #expect(sharing.otherSettings == ["deploy", "extra_hosts", "ipc", "pid"])
        let aliased = try service(#"{"image":"a","networks":{"default":{"aliases":["database"]}}}"#)
        #expect(aliased.otherSettings == ["network aliases"])
        #expect(try service(#"{"image":"a","networks":{"default":null},"pid":""}"#).otherSettings.isEmpty)

        // Docker cannot be told "no command" beside an image's own entry point.
        #expect(try service(#"{"image":"a","command":[]}"#).otherSettings == ["command: []"])
        #expect(try service(#"{"image":"a","command":[],"entrypoint":["/bin/server"]}"#).otherSettings.isEmpty)
        #expect(try service(#"{"image":"a","command":null}"#).otherSettings.isEmpty)

        #expect(try service(#"{"image":"a","healthcheck":{"disable":true}}"#).healthCheck?.command == "")
        #expect(try service(#"{"image":"a","healthcheck":{"test":["NONE"]}}"#).healthCheck?.command == "")
        #expect(try service(#"{"image":"a","healthcheck":{"test":["CMD","true"]}}"#).healthCheck?.command.isEmpty == false)
        #expect(try service(#"{"image":"a"}"#).healthCheck == nil)
        // Timing for the image's own check is not passed on, and is said.
        let timed = try service(#"{"image":"a","healthcheck":{"interval":"5s","retries":2}}"#)
        #expect(timed.healthCheck == nil && timed.otherSettings == ["healthcheck timing"])
        #expect(try service(#"{"image":"a","healthcheck":{"test":["CMD","true"],"interval":"5s"}}"#).otherSettings.isEmpty)
    }

    @Test("A variable the file takes from this Mac is left empty and named, never copied")
    func hostVariables() async throws {
        let project = try ContainerProjectFixture("F12-compose-two-services")
        defer { project.remove() }
        let compose = try RecordedCompose("F12-compose-two-services", for: project)
        // Compose's own words, once for each place the file uses the name.
        compose.warnings = """
        time="2026-12-22T11:09:38-08:00" level=warning msg="The \\"GITHUB_TOKEN\\" variable is not set. Defaulting to a blank string."
        time="2026-12-22T11:09:38-08:00" level=warning msg="The \\"GITHUB_TOKEN\\" variable is not set. Defaulting to a blank string."
        WARN[0000] The "NPM_TOKEN" variable is not set. Defaulting to a blank string.
        """
        let found = await definitions(project, compose: compose.reader)

        #expect(found.map(\.isUsable) == [true, true])
        for definition in found {
            #expect(items(definition).suffix(2) == ["${GITHUB_TOKEN} in the Compose file", "${NPM_TOKEN} in the Compose file"])
            #expect(reason("${GITHUB_TOKEN} in the Compose file", in: definition)
                == "It copies GITHUB_TOKEN from this Mac. ASTRA does not pass the Mac's own variables into a project's container.")
        }
    }

    @Test("A .env beside the Compose file that links out of the folder stops the reading before Compose opens it")
    func linkedVariableFile() async throws {
        let project = try ContainerProjectFixture("F12-compose-two-services")
        let outside = try ContainerProjectFixture(files: ["secrets.env": "TOKEN=a-secret\n"])
        defer { project.remove(); outside.remove() }
        let compose = try RecordedCompose("F12-compose-two-services", for: project)

        // The project's own is read by Compose as always.
        try project.write("GREETING=hello\n", to: ".env")
        #expect(await definitions(project, compose: compose.reader).map(\.isUsable) == [true, true])

        try FileManager.default.removeItem(at: project.url(".env"))
        try FileManager.default.createSymbolicLink(atPath: project.url(".env").path, withDestinationPath: outside.url("secrets.env").path)
        let calls = compose.calls.count
        let found = await definitions(project, compose: compose.reader)
        #expect(found.map(\.isUsable) == [false])
        #expect(found.first?.issue?.contains("link to a file outside this workspace folder") == true)
        #expect(compose.calls.count == calls)
    }

    // MARK: - What cannot be read

    @Test("Without the Compose plugin the source is unavailable and says what to install, and the Dockerfile is offered instead")
    func missingPlugin() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        for words in [
            "docker: unknown command: docker compose\n\nRun 'docker --help' for more information",
            "docker: 'compose' is not a docker command.\nSee 'docker --help'",
            "unknown shorthand flag: 'f' in -f"
        ] {
            let found = await definitions(project, compose: RefusingCompose(words: words).reader)
            #expect(found.map(\.environment.kind) == [.dockerCompose, .dockerfile])
            #expect(found.map(\.isUsable) == [false, true])
            #expect(found.first?.issue == ComposeReadFailure.pluginMissing.issue)
            #expect(found.first?.issue?.contains("Install Docker Compose") == true)
        }
    }

    @Test("A file Compose cannot read says so in Compose's words; one with no workspace service says that")
    func unreadable() async throws {
        let project = try ContainerProjectFixture(files: ["compose.yaml": "services:\n  db:\n    image: redis:7-alpine\n"])
        defer { project.remove() }
        let refused = await definitions(
            project, compose: RefusingCompose(words: "validating compose.yaml: services.db Additional property imge is not allowed").reader
        )
        #expect(refused.map(\.isUsable) == [false])
        #expect(refused.first?.issue == "Docker Compose could not read the project's Compose file. "
            + "validating compose.yaml: services.db Additional property imge is not allowed")

        let none = await definitions(
            project, compose: RecordedCompose(answer: #"{"name":"p","services":{"db":{"image":"redis:7-alpine"}}}"#).reader
        )
        #expect(none.first?.issue == "No service in the Compose file builds from or mounts this workspace folder.")

        let garbled = await definitions(project, compose: RecordedCompose(answer: "not json").reader)
        #expect(garbled.first?.issue?.contains("Its answer was not the project.") == true)
    }

    @Test("A dev container comes before a Compose file, and a Compose file before a Dockerfile")
    func sourceOrder() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        // The Dockerfile beside the Compose file is not offered on its own.
        #expect(await definitions(project, compose: compose.reader).map(\.environment.kind) == [.dockerCompose])

        try project.write(#"{ "image": "alpine:3.20" }"#, to: ".devcontainer.json")
        #expect(await definitions(project, compose: compose.reader).map(\.environment.kind) == [.devcontainer])
    }

    @Test("A dev container's Compose file outside the folder, or a service it does not have, is said plainly")
    func devContainerComposeProblems() async throws {
        let project = try ContainerProjectFixture("F13-dev-container-compose")
        defer { project.remove() }
        let compose = try RecordedCompose("F13-dev-container-compose", for: project)

        try project.write(#"{ "dockerComposeFile": "compose.yaml", "service": "missing" }"#, to: ".devcontainer/devcontainer.json")
        let missing = await definitions(project, compose: compose.reader)
        #expect(missing.first?.issue == "The Compose file has no service called missing.")

        try project.write(#"{ "dockerComposeFile": "../../compose.yaml", "service": "app" }"#, to: ".devcontainer/devcontainer.json")
        let outside = await definitions(project, compose: compose.reader)
        #expect(outside.first?.issue?.contains("outside this workspace folder") == true)

        try project.write(
            #"{ "dockerComposeFile": "compose.yaml", "service": "app", "runServices": ["app", "gone"] }"#, to: ".devcontainer/devcontainer.json"
        )
        let gone = try #require(await definitions(project, compose: compose.reader).first)
        #expect(gone.isUsable)
        #expect(items(gone).filter { $0 == "Service gone" }.count == 1)
        #expect(!items(gone).contains("Service app"))

        // Said also on a Mac that has the tool: the image is the service's.
        try project.write(
            #"{ "dockerComposeFile": "compose.yaml", "service": "app", "features": { "ghcr.io/devcontainers/features/node:1": {} } }"#,
            to: ".devcontainer/devcontainer.json"
        )
        let featured = try #require(await ContainerDefinitionResolver.definitions(
            folder: project.path, title: "App", hostEnvironment: [:], featureTool: true, compose: compose.reader
        ).first)
        #expect(featured.isUsable && featured.environment.featureBuild == nil)
        #expect(items(featured).filter { $0 == "Features ghcr.io/devcontainers/features/node:1" }.count == 1)

        try project.write(#"{ "dockerComposeFile": "compose.yaml" }"#, to: ".devcontainer/devcontainer.json")
        let unnamed = await definitions(project, compose: compose.reader)
        #expect(unnamed.first?.issue == "The dev container file names a Compose file and no service to work in.")
    }

    @Test("What a dev container file says about its container means the Compose service's checkout and variables")
    func devContainerSubstitutions() async throws {
        let project = try ContainerProjectFixture("F13-dev-container-compose")
        defer { project.remove() }
        let compose = try RecordedCompose("F13-dev-container-compose", for: project)
        // No workspace folder of its own: the service says where the checkout is.
        try project.write(#"""
        {
          "dockerComposeFile": "compose.yaml", "service": "app",
          "remoteEnv": { "COPY": "${containerEnv:MODE}", "HERE": "${containerWorkspaceFolder}" },
          "postCreateCommand": "ls ${containerWorkspaceFolder}"
        }
        """#, to: ".devcontainer/devcontainer.json")
        let found = try #require(await definitions(project, compose: compose.reader).first)

        #expect(found.isUsable)
        #expect(found.environment.containerWorkingDirectory == "/workspaces/project")
        #expect(found.environment.containerVariables?["COPY"] == "development")
        #expect(found.environment.containerVariables?["HERE"] == "/workspaces/project")
        let commands = (found.environment.setupCommands ?? []).map { $0.arguments.joined(separator: " ") }
        #expect(commands.count == 1 && commands[0].hasSuffix("ls /workspaces/project"))
    }

    @Test("A service beside the workspace's own runs in the folder its project names, the root folder too")
    func companionWorkingDirectory() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        for folder in ["/", "/srv/data"] {
            let answer = #"{"services":{"app":{"image":"python:3.12","volumes":[{"type":"bind","source":"\#(project.path)","target":"/app"}],"#
                + #""depends_on":{"db":{"condition":"service_started"}}},"db":{"image":"postgres:16","working_dir":"\#(folder)"}}}"#
            let found = try #require(await definitions(project, compose: RecordedCompose(answer: answer).reader).first)
            #expect(found.environment.companionServices?.map(\.workingDirectory) == [folder])
        }
    }

    @Test("A variable a service only passes through by name is reported, for the workspace's service and for one beside it")
    func passedThroughVariables() async throws {
        let project = try ContainerProjectFixture(files: ["compose.yaml": "services: {}\n"])
        defer { project.remove() }
        let answer = #"{"services":{"app":{"image":"python:3.12","environment":{"API_KEY":null,"MODE":"dev"},"#
            + #""volumes":[{"type":"bind","source":"\#(project.path)","target":"/app"}],"#
            + #""depends_on":{"db":{"condition":"service_started"}}},"db":{"image":"postgres:16","environment":{"DB_KEY":null}}}}"#
        let found = try #require(await definitions(project, compose: RecordedCompose(answer: answer).reader).first)
        #expect(found.isUsable && found.environment.containerVariables == ["MODE": "dev"])
        #expect(found.environment.unsetContainerVariables == ["API_KEY"])
        #expect(found.environment.companionServices?.first?.unsetVariables == ["DB_KEY"])
        #expect(items(found) == ["Variable API_KEY", "Service db: variable DB_KEY"])
        #expect(reason("Variable API_KEY", in: found)?.contains("write it in the project's .env file") == true)
    }

    @Test("The resolved variable-file pass replaces unset names as well as values")
    func resolvedVariableFileUnsets() throws {
        let first = #"{"services":{"app":{"env_file":[{"path":"/workspace/app.env"}],"environment":{"OLD":null,"NEW":"value"}}}}"#
        let second = #"{"services":{"app":{"environment":{"OLD":"value","NEW":null}}}}"#
        let original = try #require(ComposeProject(json: Data(first.utf8)))
        let resolved = try #require(ComposeProject(json: Data(second.utf8)))
        let result = try #require(original.takingVariables(from: resolved, inside: "/workspace").services["app"])
        #expect(result.environment == ["OLD": "value"])
        #expect(result.unsetVariables == ["NEW"])
    }

    // MARK: - Compose's own notation

    @Test("Durations, health checks and ports are read as Compose prints them")
    func notation() throws {
        #expect(ComposeService.seconds("1m30s") == 90)
        #expect(ComposeService.seconds("2s") == 2)
        #expect(ComposeService.seconds("500ms") == 1)
        #expect(ComposeService.seconds("1h0m0s") == 3_600)
        #expect(ComposeService.seconds("soon") == nil)

        let json = #"""
        {"services":{"db":{"image":"postgres:16","init":true,"user":"postgres","working_dir":"/var/lib/postgresql",
        "healthcheck":{"test":["CMD-SHELL","pg_isready -U postgres"],"interval":"10s","start_period":"1m0s"},
        "ports":[{"target":5432,"published":"5432"},{"target":9187}],"platform":"linux/amd64",
        "environment":{"POSTGRES_DB":"app","PASSED_THROUGH":null,"PORT":5432}}}}
        """#
        let service = try #require(ComposeProject(json: Data(json.utf8))?.services["db"])
        #expect(service.healthCheck == .init(command: "pg_isready -U postgres", interval: 10, timeout: nil, retries: nil, startPeriod: 60))
        #expect(service.publishedPorts == ["5432:5432", "9187"])
        #expect(service.usesInit && service.user == "postgres" && service.workingDirectory == "/var/lib/postgresql")
        // A variable the file only passes through has no value to give.
        #expect(service.environment == ["POSTGRES_DB": "app", "PORT": "5432"] && service.unsetVariables == ["PASSED_THROUGH"])
        // A setting ASTRA does not apply is named, so it can be reported.
        #expect(service.otherSettings == ["platform"])
    }
}
