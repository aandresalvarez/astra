import Foundation
import Testing
import ASTRACore
@testable import ASTRA

/// What ASTRA reads from a project's own container files. The fixture names
/// are those of `docs/specs/2026-12-18-project-container-environments.md`.
@Suite("Container definition resolver")
struct ContainerDefinitionResolverTests {
    private let host = ["HOME": "/Users/me", "USER": "me", "FIXTURE_TOKEN": "a-secret"]

    private func definitions(_ project: ContainerProjectFixture) -> [ResolvedContainerDefinition] {
        // As on a Mac without the dev container build tool; with it: `DevContainerFeatureBuildTests`.
        ContainerDefinitionResolver.definitions(folder: project.path, title: "App", hostEnvironment: host, featureTool: false)
    }

    private func only(_ project: ContainerProjectFixture) throws -> ResolvedContainerDefinition {
        let found = definitions(project)
        #expect(found.count == 1)
        return try #require(found.first)
    }

    private func devContainer(_ json: String, files: [String: String] = [:]) throws -> ResolvedContainerDefinition {
        let project = try ContainerProjectFixture(
            files: files.merging([".devcontainer/devcontainer.json": json]) { first, _ in first }
        )
        defer { project.remove() }
        return try #require(definitions(project).first { $0.environment.kind == .devcontainer })
    }

    private func items(_ definition: ResolvedContainerDefinition) -> [String] {
        (definition.environment.leftOutItems ?? []).map(\.item)
    }

    // MARK: - Fixtures

    @Test("F2: a Dockerfile is built from its own folder, with the fingerprint in the tag")
    func oneStageDockerfile() throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let definition = try only(project)
        let environment = definition.environment

        #expect(definition.isUsable)
        #expect(environment.kind == .dockerfile)
        #expect(environment.dockerfilePath == project.url("Dockerfile").path)
        #expect(environment.buildContextPath == project.path)
        #expect(environment.buildTarget == nil)
        #expect(environment.buildArguments == nil)
        // The image's own folder replaces this once the image exists.
        #expect(environment.containerWorkingDirectory == "/workspace")
        #expect(environment.configFingerprint?.hasPrefix("sha256:") == true)
        let image = try #require(environment.image)
        #expect(image.hasPrefix(DockerWorkspaceDiscoveryService.generatedImageName(for: project.path) + ":def-"))
        #expect(ContainerDefinitionFingerprint.isDefinitionTag(String(image.split(separator: ":").last ?? "")))
        #expect(DockerExecutionPlanner.isSafeDockerImageReference(image))
        #expect(environment.leftOutItems == nil)
    }

    @Test("F3: a Dockerfile with several stages and no named one builds the last")
    func twoStageDockerfile() throws {
        let project = try ContainerProjectFixture("F3-two-stages")
        defer { project.remove() }
        let environment = try only(project).environment

        #expect(environment.buildTarget == nil)
        let request = try #require(DockerImageBuildRequest(environment: environment))
        #expect(!request.dockerArguments.contains("--target"))
    }

    @Test("F7: a dev container that names an image runs that image at the standard path")
    func devContainerImage() throws {
        let project = try ContainerProjectFixture("F7-dev-container-image")
        defer { project.remove() }
        let definition = try only(project)
        let environment = definition.environment

        #expect(definition.isUsable)
        #expect(environment.kind == .devcontainer)
        #expect(environment.image == "python:3.12-slim")
        #expect(environment.containerWorkingDirectory == "/workspaces/F7-dev-container-image")
        #expect(environment.dockerfilePath == nil)
        #expect(DockerImageBuildRequest(environment: environment) == nil)
        #expect(environment.leftOutItems == nil)
    }

    @Test("F8: a dev container build keeps its stage, context, arguments, path, volumes, variables and setup")
    func devContainerBuild() throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let definition = try only(project)
        let environment = definition.environment

        #expect(definition.issue == nil)
        #expect(environment.dockerfilePath == project.url("docker/Dockerfile").path)
        #expect(environment.buildContextPath == project.path)
        #expect(environment.buildTarget == "development")
        #expect(environment.buildArguments == [
            "GREETING": "hello // not a comment", "FOLDER": "F8-dev-container-build"
        ])
        #expect(environment.containerWorkingDirectory == "/srv/fixture")
        #expect(environment.user == "dev")
        #expect(environment.namedVolumes == [
            .init(name: "fixture-packages", containerPath: "/srv/fixture/.venv"),
            .init(name: "fixture-cache", containerPath: "/var/cache/fixture")
        ])
        #expect(environment.containerVariables == [
            "PROJECT_HOME": "/srv/fixture", "MODE": "development",
            "PROJECT_BIN": "/srv/fixture/bin", "REGION": "us"
        ])
        // `${SHELL_VARIABLE}` is the shell's, not the definition's.
        #expect(environment.setupCommands == [
            .init(phase: .create, group: "postCreateCommand", arguments: [
                "/bin/sh", "-c", "echo created > .venv/created && echo \"${SHELL_VARIABLE}\""
            ]),
            .init(phase: .start, group: "postStartCommand", arguments: ["sh", "-c", "echo started"])
        ])
        #expect(environment.leftOutItems == nil)
        // Recorded, never a mount: the mount planner is the only owner of those.
        #expect(environment.mounts.isEmpty)
    }

    @Test("F9: nothing a definition asks for widens the boundary, and each refusal is recorded")
    func devContainerBoundary() throws {
        let project = try ContainerProjectFixture("F9-dev-container-boundary")
        defer { project.remove() }
        let definition = try only(project)
        let environment = definition.environment

        #expect(definition.isUsable)
        #expect(!environment.privileged)
        #expect(environment.networkMode == "bridge")
        #expect(environment.mounts.isEmpty)
        #expect(environment.namedVolumes == nil)
        #expect(environment.setupCommands == nil)
        #expect(environment.containerVariables == ["KEPT": "yes", "FROM_RUN_ARGS": "1"])

        let left = items(definition)
        for expected in [
            "Privileged mode", "Added capabilities (SYS_PTRACE)", "Added capabilities (NET_ADMIN)",
            "Security options (seccomp=unconfined)", "Host networking", "Docker socket",
            "Published ports (3000, 8080:80, 5432)", "Published ports (9000:9000)",
            "Command initializeCommand", "Mount at /root/.ssh", "Mount at /data", "Mount at /mac-home",
            "Variable TOKEN", "Docker option --device /dev/fuse"
        ] {
            #expect(left.contains(expected), "\(expected) is missing from \(left)")
        }
        #expect(left.count == 14)
        #expect((environment.leftOutItems ?? []).allSatisfy { !$0.reason.isEmpty })
        // A refused secret is named, never copied, wherever the snapshot goes.
        #expect(ExecutionEnvironmentStore.encode(environment)?.contains("a-secret") == false)
        #expect(!environment.signatureFingerprint.contains("a-secret"))
    }

    @Test("F14: the definition is found in the folder that has it")
    func definitionInAnotherFolder() throws {
        let project = try ContainerProjectFixture("F14-two-folders")
        defer { project.remove() }
        let found = DockerWorkspaceDiscoveryService.candidates(
            primaryPath: project.url("app").path, additionalPaths: [project.url("tools").path]
        )

        #expect(found.count == 1)
        let environment = try #require(found.first?.environment)
        #expect(environment.sourcePath == project.url("tools").path)
        #expect(environment.containerWorkingDirectory == "/srv/tools")
        #expect(environment.image == "alpine:3.20")
    }

    // MARK: - Source order

    @Test("A usable dev container comes before the Dockerfile; an unusable one leaves it in place")
    func sourceOrder() throws {
        let project = try ContainerProjectFixture(files: [
            "Dockerfile": "FROM alpine:3.20\n", ".devcontainer.json": #"{ "image": "alpine:3.20" }"#
        ])
        defer { project.remove() }
        #expect(definitions(project).map(\.environment.kind) == [.devcontainer])

        try project.write(#"{ "dockerComposeFile": "compose.yaml", "service": "app" }"#, to: ".devcontainer.json")
        let found = definitions(project)
        #expect(found.map(\.environment.kind) == [.devcontainer, .dockerfile])
        #expect(found.map(\.isUsable) == [false, true])
        #expect(found.first?.issue?.contains("Compose") == true)
    }

    @Test("Several dev containers are all offered, under the names they give themselves")
    func severalDevContainers() throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer/python/devcontainer.json": #"{ "name": "Python", "image": "python:3.12" }"#,
            ".devcontainer/node/devcontainer.json": #"{ "image": "node:22" }"#
        ])
        defer { project.remove() }

        #expect(definitions(project).map(\.environment.displayName) == ["App node", "App Python"])
    }

    @Test("A project with no container files has no definition")
    func noDefinition() throws {
        let project = try ContainerProjectFixture(files: ["README.md": "hello"])
        defer { project.remove() }
        #expect(definitions(project).isEmpty)
    }

    // MARK: - Fingerprint

    @Test("The same files give the same image; any change gives another")
    func fingerprintFollowsContent() throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let first = try only(project).environment
        // Rewriting a file with the same bytes changes its date, not its meaning.
        let dockerfile = try String(contentsOf: project.url("docker/Dockerfile"), encoding: .utf8)
        try project.write(dockerfile, to: "docker/Dockerfile")
        #expect(try only(project).environment == first)

        try project.write(dockerfile + "\nRUN true\n", to: "docker/Dockerfile")
        let changed = try only(project).environment
        #expect(changed.configFingerprint != first.configFingerprint)
        #expect(changed.image != first.image)
        // So a task pinned to the earlier one is not moved by the edit.
        #expect(changed.id != first.id)
    }

    @Test("A value copied from this Mac is part of which environment it is", arguments: [
        #"{ "build": { "dockerfile": "../Dockerfile", "args": { "WHO": "${localEnv:USER}" } } }"#,
        #"{ "image": "alpine:3.20", "containerEnv": { "WHO": "${localEnv:USER}" } }"#
    ])
    func identityCoversSubstitutions(json: String) throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer/devcontainer.json": json, "Dockerfile": "FROM alpine:3.20\n"
        ])
        defer { project.remove() }
        func environment(user: String, title: String = "App") throws -> WorkspaceExecutionEnvironment {
            try #require(ContainerDefinitionResolver.definitions(
                folder: project.path, title: title, hostEnvironment: ["USER": user]
            ).first?.environment)
        }

        let mine = try environment(user: "me")
        #expect(try environment(user: "other").id != mine.id)
        #expect(try environment(user: "me").id == mine.id)
        // A workspace that is renamed keeps its environment.
        #expect(try environment(user: "me", title: "Renamed").id == mine.id)
    }

    @Test("Two folders with the same name and the same Dockerfile do not share an image")
    func fingerprintCoversTheFolder() throws {
        let one = try ContainerProjectFixture("F2-one-stage")
        let other = try ContainerProjectFixture("F2-one-stage")
        defer { one.remove(); other.remove() }

        #expect(try only(one).environment.configFingerprint == only(other).environment.configFingerprint)
        #expect(try only(one).environment.image != only(other).environment.image)
    }

    // MARK: - Files that cannot be used

    @Test("A definition ASTRA cannot run says why", arguments: [
        ("{", "not valid JSON"),
        ("{}", "names no image"),
        (#"{ "image": "--privileged" }"#, "not an image name"),
        (#"{ "image": "app:${localEnv:FIXTURE_TOKEN}" }"#, "FIXTURE_TOKEN"),
        (#"{ "image": "alpine", "workspaceFolder": "/etc" }"#, "/etc"),
        (#"{ "image": "alpine", "workspaceMount": "type=bind,source=${localWorkspaceFolder},target=/srv/${localEnv:PROJECT_ROOT}" }"#, "PROJECT_ROOT"),
        (#"{ "image": "alpine", "workspaceMount": "type=bind,source=${localWorkspaceFolder}${localEnv:PART},target=/srv/app" }"#, "PART"),
        (#"{ "image": "alpine", "workspaceFolder": "/srv/a:/b" }"#, "/srv/a:/b"),
        (#"{ "build": { "dockerfile": "Dockerfile" } }"#, "not there"),
        (#"{ "build": { "dockerfile": "../Dockerfile", "context": "../.." } }"#, "outside this workspace folder"),
        (#"{ "build": { "dockerfile": "/etc/hosts" } }"#, "outside this workspace folder"),
        (#"{ "build": { "dockerfile": "../Dockerfile", "target": "--network=host" } }"#, "not a build stage name")
    ])
    func unusableDefinitions(json: String, reason: String) throws {
        let definition = try devContainer(json, files: ["Dockerfile": "FROM alpine:3.20\n"])
        #expect(!definition.isUsable)
        #expect(definition.issue?.contains(reason) == true, "\(definition.issue ?? "usable")")
        #expect(definition.environment.image == nil)
        #expect(definition.issue?.contains("a-secret") != true)
    }

    @Test("A build cannot leave the workspace folder through a symbolic link")
    func symbolicLinkOutOfTheFolder() throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer/devcontainer.json": #"{ "build": { "dockerfile": "../Dockerfile", "context": "../shared" } }"#,
            "Dockerfile": "FROM alpine:3.20\n"
        ])
        defer { project.remove() }
        let outside = project.root.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: project.url("shared"), withDestinationURL: outside)

        #expect(definitions(project).first?.issue?.contains("outside this workspace folder") == true)

        // The same for a plain Dockerfile that is itself a link.
        try "FROM alpine:3.20\n".write(to: outside.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: project.url(".devcontainer"))
        try FileManager.default.removeItem(at: project.url("Dockerfile"))
        try FileManager.default.createSymbolicLink(
            at: project.url("Dockerfile"), withDestinationURL: outside.appendingPathComponent("Dockerfile")
        )
        let linked = try only(project)
        #expect(!linked.isUsable)
        #expect(linked.environment.image == nil)
    }

    // MARK: - Reading the file

    @Test("The older top-level spelling of a build is read too")
    func olderBuildSpelling() throws {
        let environment = try devContainer(
            #"{ "dockerFile": "../Dockerfile", "context": ".." }"#, files: ["Dockerfile": "FROM alpine:3.20\n"]
        ).environment
        #expect(environment.dockerfilePath?.hasSuffix("/project/Dockerfile") == true)
        #expect(environment.buildContextPath?.hasSuffix("/project") == true)
    }

    @Test("A workspace folder inside the standard path does not move the checkout")
    func workspaceFolderInsideTheCheckout() throws {
        let environment = try devContainer(
            #"{ "image": "alpine", "workspaceFolder": "/workspaces/${localWorkspaceFolderBasename}/packages/web" }"#
        ).environment
        #expect(environment.containerWorkingDirectory == "/workspaces/project")
    }

    @Test("The folder to open is not the mount, and is what the file's own variables name")
    func folderToOpenIsNotTheMount() throws {
        let mounted = try devContainer(#"""
        { "image": "alpine", "workspaceFolder": "/workspace/backend",
          "workspaceMount": "source=${localWorkspaceFolder},target=/workspace,type=bind",
          "containerEnv": { "PYTHONPATH": "${containerWorkspaceFolder}/src" } }
        """#).environment
        #expect(mounted.containerWorkingDirectory == "/workspace")
        #expect(mounted.containerVariables == ["PYTHONPATH": "/workspace/backend/src"])

        let parent = try devContainer(#"{ "image": "alpine", "workspaceFolder": "/workspaces" }"#).environment
        #expect(parent.containerWorkingDirectory == "/workspaces/project")
        let same = try devContainer(#"""
        { "image": "alpine", "workspaceFolder": "/srv/app",
          "workspaceMount": "source=${localWorkspaceFolder},target=${containerWorkspaceFolder},type=bind" }
        """#).environment
        #expect(same.containerWorkingDirectory == "/srv/app")
    }

    @Test("Host variables that describe the person's session are copied; any other needs a default")
    func hostVariables() throws {
        let definition = try devContainer(#"""
        { "image": "alpine", "containerEnv": {
            "HOST_HOME": "${localEnv:HOME}${localEnv:USERPROFILE}", "WITH_DEFAULT": "${localEnv:FIXTURE_TOKEN:none}",
            "SECRET": "${localEnv:FIXTURE_TOKEN}", "FROM_IMAGE": "${containerEnv:PATH}:/x", "COUNT": 3, "FLAG": true
        } }
        """#)
        #expect(definition.environment.containerVariables == [
            "HOST_HOME": "/Users/me", "WITH_DEFAULT": "none", "COUNT": "3", "FLAG": "true",
            // Only the image can answer, so it is filled in when the container is made.
            "FROM_IMAGE": "${containerEnv:PATH}:/x"
        ])
        #expect(items(definition) == ["Variable SECRET"])
    }

    @Test("What the commands ask for wins over how the container starts, and may refer to it")
    func remoteVariablesComeLast() throws {
        let definition = try devContainer(#"""
        { "image": "alpine", "containerEnv": { "MODE": "first", "KEPT": "yes" },
          "runArgs": ["--env", "MODE=base", "-e", "ROOT=/opt/tools"],
          "remoteEnv": { "MODE": "development", "TOOLS": "${containerEnv:ROOT}/bin" } }
        """#)
        #expect(definition.environment.containerVariables == [
            "MODE": "development", "KEPT": "yes", "ROOT": "/opt/tools", "TOOLS": "/opt/tools/bin"
        ])
        #expect(definition.environment.leftOutItems?.isEmpty != false)
    }

    @Test("Setup commands keep their order, and named ones may run together")
    func setupCommandOrder() throws {
        let environment = try devContainer(#"""
        { "image": "alpine",
          "postStartCommand": "start", "postCreateCommand": { "b": "two", "a": ["one", "x"] },
          "onCreateCommand": "first", "updateContentCommand": "" }
        """#).environment
        let commands = try #require(environment.setupCommands)
        #expect(commands.map(\.group) == ["onCreateCommand", "postCreateCommand", "postCreateCommand", "postStartCommand"])
        #expect(commands.map(\.arguments.last) == ["first", "x", "two", "start"])
        #expect(commands.map(\.phase) == [.create, .create, .create, .start])
    }

    @Test("Features and build options are reported, not silently dropped")
    func unsupportedParts() throws {
        let definition = try devContainer(#"""
        { "build": { "dockerfile": "../Dockerfile", "context": "..", "options": ["--network=host"] },
          "features": { "ghcr.io/devcontainers/features/node:1": {} },
          "mounts": ["type=tmpfs,target=/scratch", "source=cache,target=/etc/x,type=volume"],
          "customizations": { "vscode": { "extensions": ["x"] } } }
        """#, files: ["Dockerfile": "FROM alpine:3.20\n"])
        #expect(definition.isUsable)
        #expect(items(definition) == [
            "Build options --network=host", "Mount at /scratch", "Mount at /etc/x",
            "Features ghcr.io/devcontainers/features/node:1"
        ])
    }

    @Test("Paths a checkout may take inside a container", arguments: [
        ("/workspace", "/workspace"), ("/srv/app/", "/srv/app"), ("/usr/src/app", "/usr/src/app"),
        ("/home/dev/../me/x", "/home/me/x"), ("/", nil), ("", nil), ("app", nil), ("/usr/bin/x", nil),
        ("/astra/task", nil), ("/mnt/astra/checkout", nil), ("/root", nil), ("/srv/../etc", nil),
        ("/srv/${X}", nil), ("/srv,ro", nil)
    ] as [(String, String?)])
    func containerPaths(path: String, expected: String?) {
        #expect(ContainerWorkspacePath.normalized(path) == expected)
    }
}
