import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
@testable import WorkspaceToolSupport

/// Dev container features ("PR 7" of
/// `docs/specs/2026-12-18-project-container-environments.md`): with the dev
/// container build tool on this Mac ASTRA has it build the image and then runs
/// the container itself; without it the features are left out and reported.
///
/// `StatefulFakeDocker` stands in for Docker and for the tool, so these assert
/// the exact command ASTRA would issue. The real ones are in
/// `ContainerProjectMatrixTests`.
@Suite("Dev container features")
@MainActor
struct DevContainerFeatureBuildTests {
    private nonisolated static let tool = "/tools/bin/devcontainer"
    private static let hello = "ghcr.io/devcontainers/feature-starter/hello:1"
    private static let secrets = [
        "GOOGLE_APPLICATION_CREDENTIALS": "/Users/me/.config/gcloud/application_default_credentials.json",
        "CLOUDSDK_CONFIG": "/Users/me/.config/gcloud", "GITHUB_TOKEN": "a-token", "AWS_SECRET_ACCESS_KEY": "a-key"
    ]

    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [WorkspaceContainerService.Step] = []
        var all: [WorkspaceContainerService.Step] { lock.withLock { _all } }
        func add(_ step: WorkspaceContainerService.Step) { lock.withLock { _all.append(step) } }
    }

    private func definition(_ project: ContainerProjectFixture, tool: Bool) throws -> ResolvedContainerDefinition {
        try #require(ContainerDefinitionResolver.definitions(
            folder: project.path, title: "App", hostEnvironment: ["HOME": "/Users/me", "FIXTURE_TOKEN": "a-secret"],
            featureTool: tool
        ).first)
    }

    private func project(_ json: String, files: [String: String] = [:]) throws -> ContainerProjectFixture {
        try ContainerProjectFixture(files: files.merging([".devcontainer/devcontainer.json": json]) { first, _ in first })
    }

    /// The Docker a launch checked, with what a person's shell can hold.
    private func runtime(_ extra: [String: String] = [:]) -> DockerRuntimeResolution {
        DockerRuntimeResolver.resolution(
            executablePath: "/fake/docker",
            environment: ["PATH": "/usr/bin:/bin", "HOME": "/Users/me", "HTTPS_PROXY": "http://proxy.test:8080"]
                .merging(extra) { $1 }
        )
    }

    private func service(_ docker: StatefulFakeDocker, tool: String? = DevContainerFeatureBuildTests.tool) -> DockerImageBuildService {
        let runtime = runtime(Self.secrets)
        return DockerImageBuildService(
            runner: docker, environment: runtime.environment, resolveDockerRuntime: { _ in runtime }, featureTool: { _ in tool }
        )
    }

    private func specification(
        _ environment: WorkspaceExecutionEnvironment, folder: String, task: UUID = UUID()
    ) throws -> WorkspaceContainerSpecification {
        var planned = environment
        planned.mounts = [.init(hostPath: folder, containerPath: environment.containerWorkingDirectory, access: .readWrite, role: .workspace)]
            + environment.effectiveCredentialProjections.map(\.mount)
        return try #require(WorkspaceContainerSpecification(environment: planned, currentDirectory: folder, taskID: task, app: "test"))
    }

    private func prepare(
        _ specification: WorkspaceContainerSpecification, on docker: StatefulFakeDocker, steps: Steps = Steps(),
        tool: String? = DevContainerFeatureBuildTests.tool
    ) async -> WorkspaceContainerProblem? {
        var service = WorkspaceContainerService(runner: docker)
        service.featureTool = { _ in tool }
        guard case .failure(let problem) = await service.prepare(specification, docker: runtime(Self.secrets), report: { steps.add($0) })
        else { return nil }
        return problem
    }

    private func toolCalls(_ docker: StatefulFakeDocker) -> [[String]] {
        zip(docker.paths, docker.calls).filter { $0.0 == Self.tool }.map(\.1)
    }

    // MARK: - What the definition becomes

    @Test("F10 without the tool: the features are left out, and the report says what to install")
    func toolMissing() throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let definition = try definition(project, tool: false)
        let environment = definition.environment

        #expect(definition.isUsable)
        // The image the definition names, as it is: it is downloaded, not built.
        #expect(environment.image == "alpine:3.20")
        #expect(environment.featureBuild == nil)
        #expect(DockerImageBuildRequest(environment: environment) == nil)
        let left = try #require(environment.leftOutItems)
        #expect(left.map(\.item) == ["Features \(Self.hello)"])
        #expect(left[0].reason.contains("is not installed on this Mac"))
        #expect(left[0].reason.contains("npm install -g @devcontainers/cli"))
    }

    @Test("F10 with the tool: the image is ASTRA's own build, under a name that says what is in it")
    func toolInstalled() throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let with = try definition(project, tool: true).environment
        let without = try definition(project, tool: false).environment

        let image = try #require(with.image)
        #expect(image.hasPrefix(DockerWorkspaceDiscoveryService.generatedImageName(for: project.path) + ":def-"))
        #expect(ContainerDefinitionFingerprint.isDefinitionTag(String(image.split(separator: ":").last ?? "")))
        #expect(with.featureBuild == ExecutionEnvironmentFeatureBuild(
            baseImage: "alpine:3.20",
            features: #"{"ghcr.io/devcontainers/feature-starter/hello:1":{"greeting":"Hello from a feature"}}"#
        ))
        #expect(with.leftOutItems == nil)
        #expect(with.containerWorkingDirectory == "/work")
        // Installing the tool makes it another environment with another image,
        // so a container made without the features is never taken for one with them.
        #expect(with.id != without.id && with.image != without.image)
        #expect(with.signatureFingerprint != without.signatureFingerprint)

        // The options are part of the name, as written.
        try project.write(
            #"{ "image": "alpine:3.20", "workspaceFolder": "/work", "features": { "\#(Self.hello)": { "greeting": "Other" } } }"#,
            to: ".devcontainer/devcontainer.json"
        )
        #expect(try definition(project, tool: true).environment.image != image)
    }

    @Test("A definition without features is the same with and without the tool")
    func noFeatures() throws {
        for name in ["F7-dev-container-image", "F8-dev-container-build", "F9-dev-container-boundary"] {
            let project = try ContainerProjectFixture(name)
            defer { project.remove() }
            #expect(try definition(project, tool: true) == definition(project, tool: false), "\(name)")
        }
    }

    @Test("An environment saved before features existed reads as it did, and one without features is saved as before")
    func savedEnvironments() throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let without = try definition(project, tool: false).environment
        let saved = try #require(ExecutionEnvironmentStore.encode(without))
        #expect(!saved.contains("featureBuild"))
        #expect(ExecutionEnvironmentStore.decode(saved) == without)

        let with = try definition(project, tool: true).environment
        #expect(ExecutionEnvironmentStore.decode(ExecutionEnvironmentStore.encode(with)) == with)
    }

    // MARK: - The command

    @Test("With the tool: ASTRA starts `devcontainer build` once, with every path named, and nothing else of the tool")
    func exactCommand() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let request = try #require(DockerImageBuildRequest(environment: try definition(project, tool: true).environment))
        let docker = StatefulFakeDocker()

        #expect(try await service(docker).buildImage(request).get() == DockerImageBuildSummary(image: request.image))

        // Docker is asked which daemon is in use, and then the tool runs once.
        #expect(docker.paths == ["/fake/docker", Self.tool])
        let arguments = try #require(docker.calls.last)
        let folder = (arguments[2] as NSString).deletingLastPathComponent
        #expect(arguments == [
            "build",
            "--workspace-folder", folder + "/workspace",
            "--config", folder + "/workspace/.devcontainer/devcontainer.json",
            "--image-name", request.image,
            "--docker-path", "/fake/docker",
            "--user-data-folder", folder + "/data"
        ])
        // The folder is ASTRA's own, not the project's, and it is gone afterwards.
        #expect(!folder.hasPrefix(project.path))
        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(docker.images[request.image] != nil)

        let given = try JSONSerialization.jsonObject(with: Data(try #require(docker.definitions.last).utf8)) as? NSDictionary
        #expect(given == ["image": "alpine:3.20", "features": [Self.hello: ["greeting": "Hello from a feature"]]] as NSDictionary)
        #expect(docker.lockfiles == [nil])
    }

    @Test("The tool is started with the Docker that was checked and a short list of this Mac's variables")
    func toolEnvironment() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let request = try #require(DockerImageBuildRequest(environment: try definition(project, tool: true).environment))
        let docker = StatefulFakeDocker()
        _ = await service(docker).buildImage(request)

        let started = try #require(docker.environments.last)
        let folder = ((try #require(docker.calls.last))[2] as NSString).deletingLastPathComponent
        #expect(Set(started.keys) == ["PATH", "HOME", "HTTPS_PROXY", "DOCKER_HOST", "DOCKER_CONTEXT", "TMPDIR"])
        // Its own folder first, for the interpreter beside it, then Docker's.
        #expect(started["PATH"] == "/tools/bin:/fake:/usr/bin:/bin")
        #expect(started["DOCKER_HOST"] == "unix:///fake.sock")
        // What it downloads goes into the folder ASTRA removes.
        #expect(started["TMPDIR"] == folder + "/tmp")
    }

    @Test("A Dockerfile build with features hands over the build and the features, and nothing else the file says")
    func dockerfileBuild() throws {
        let project = try project(#"""
        { "build": { "dockerfile": "Dockerfile", "context": "..", "target": "dev", "args": { "FLAVOR": "plain" },
                     "options": ["--network=host", "--secret", "id=x,src=/etc/passwd"] },
          "initializeCommand": "touch /tmp/ran-on-the-mac",
          "privileged": true, "capAdd": ["SYS_ADMIN"],
          "mounts": ["source=/var/run/docker.sock,target=/var/run/docker.sock,type=bind", "source=/etc,target=/host-etc,type=bind"],
          "runArgs": ["--network=host"],
          "postCreateCommand": "echo set up",
          "features": {
            "ghcr.io/devcontainers/features/docker-in-docker:2": { "version": "latest", "moby": true },
            "ghcr.io/devcontainers/features/node:1": "20",
            "./local-feature": {}
          },
          "overrideFeatureInstallOrder": ["ghcr.io/devcontainers/features/node"] }
        """#, files: [
            ".devcontainer/Dockerfile": "FROM alpine:3.20 AS dev\nARG FLAVOR\n",
            ".devcontainer/local-feature/install.sh": "echo local\n"
        ])
        defer { project.remove() }
        let environment = try definition(project, tool: true).environment
        let request = try #require(DockerImageBuildRequest(environment: environment))
        let written = try #require(request.featureBuild?.definition)
        let root = try #require(JSONSerialization.jsonObject(with: Data(written.utf8)) as? [String: Any])

        #expect(root.keys.sorted() == ["build", "features", "overrideFeatureInstallOrder"])
        let expected: NSDictionary = [
            "dockerfile": project.url(".devcontainer/Dockerfile").path, "context": project.path,
            "target": "dev", "args": ["FLAVOR": "plain"]
        ]
        #expect(root["build"] as? NSDictionary == expected)
        #expect(environment.dockerfilePath == project.url(".devcontainer/Dockerfile").path)
        #expect(environment.buildContextPath == project.path)
        #expect(root["features"] as? NSDictionary == [
            "ghcr.io/devcontainers/features/docker-in-docker:2": ["version": "latest", "moby": true],
            "ghcr.io/devcontainers/features/node:1": "20"
        ] as NSDictionary)
        #expect(root["overrideFeatureInstallOrder"] as? [String] == ["ghcr.io/devcontainers/features/node"])
        // A command meant for this Mac, raw Docker options and mounts never reach the tool.
        for word in ["initializeCommand", "ran-on-the-mac", "options", "--network", "--secret", "privileged", "SYS_ADMIN",
                     "docker.sock", "host-etc", "postCreateCommand", "local-feature"] {
            #expect(!written.contains(word), "\(word)")
        }

        // They are still left out of the container, and still reported.
        let left = (environment.leftOutItems ?? []).map(\.item)
        for item in ["Privileged mode", "Added capabilities (SYS_ADMIN)", "Docker socket", "Mount at /host-etc",
                     "Host networking", "Command initializeCommand", "Feature ./local-feature"] {
            #expect(left.contains(item), "\(item) in \(left)")
        }
        #expect(left.contains { $0.hasPrefix("Build options") })
        #expect(!left.contains { $0.hasPrefix("Features ") })
        #expect(!environment.privileged && environment.networkMode == "bridge" && environment.mounts.isEmpty)
    }

    @Test("The tool is told the users the definition names, so a feature sets its tools up for them")
    func users() throws {
        func handed(_ rest: String) throws -> [String: Any] {
            let project = try project(#"{ "image": "alpine:3.20", "features": { "\#(Self.hello)": {} }\#(rest) }"#)
            defer { project.remove() }
            let environment = try #require(ContainerDefinitionResolver.definitions(
                folder: project.path, title: "Sample", hostEnvironment: ["USER": "sam"], featureTool: true
            ).first).environment
            let written = try #require(DockerImageBuildRequest(environment: environment)?.featureBuild?.definition)
            return try #require(JSONSerialization.jsonObject(with: Data(written.utf8)) as? [String: Any])
        }
        #expect(try handed("").keys.sorted() == ["features", "image"])

        let both = try handed(#", "remoteUser": "${localEnv:USER}", "containerUser": "builder""#)
        #expect(both["remoteUser"] as? String == "sam")
        #expect(both["containerUser"] as? String == "builder")
        #expect(both.keys.sorted() == ["containerUser", "features", "image", "remoteUser"])

        // A user that cannot be filled in is not handed over as text for the tool to fill in.
        #expect(try handed(#", "remoteUser": "${localEnv:SECRET_NAME}""#).keys.sorted() == ["features", "image"])
    }

    @Test("Another image under the features, or another user to set up, is another image")
    func identityOfTheBuild() throws {
        // One folder and one file each time: only what `${localEnv:USER}` stands for differs.
        func images(_ json: String) throws -> [String] {
            let project = try project(json)
            defer { project.remove() }
            return try ["sam", "kim"].map { user in
                let environment = try #require(ContainerDefinitionResolver.definitions(
                    folder: project.path, title: "Sample", hostEnvironment: ["USER": user], featureTool: true
                ).first).environment
                #expect(environment.featureBuild != nil)
                return try #require(environment.image)
            }
        }
        let based = try images(#"{ "image": "registry.example/${localEnv:USER}/dev:1", "features": { "\#(Self.hello)": {} } }"#)
        #expect(based[0] != based[1])
        let usered = try images(#"{ "image": "alpine:3.20", "remoteUser": "${localEnv:USER}", "features": { "\#(Self.hello)": {} } }"#)
        #expect(usered[0] != usered[1])
    }

    @Test("A value of this Mac reaches a feature only by ASTRA's own rules, never by the tool's")
    func substitutions() throws {
        let allowed = try project(#"""
        { "image": "alpine:3.20", "features": {
            "ghcr.io/example/a:1": { "home": "${localEnv:HOME}" },
            "ghcr.io/example/b:1": { "token": "${localEnv:FIXTURE_TOKEN}" } } }
        """#)
        defer { allowed.remove() }
        let environment = try definition(allowed, tool: true).environment
        #expect(environment.featureBuild?.features == #"{"ghcr.io/example/a:1":{"home":"/Users/me"}}"#)
        let left = try #require(environment.leftOutItems)
        #expect(left.map(\.item) == ["Feature ghcr.io/example/b:1"])
        #expect(left[0].reason.contains("FIXTURE_TOKEN"))

        // Text that would only become a substitution once ASTRA has made its own.
        let nested = try project(#"""
        { "image": "alpine:3.20", "features": { "ghcr.io/example/a:1": { "x": "${localEnv:NOPE:${localEnv:HOME}}" } } }
        """#)
        defer { nested.remove() }
        let refused = try definition(nested, tool: true).environment
        #expect(refused.featureBuild == nil)
        #expect(refused.image == "alpine:3.20")
        #expect(refused.leftOutItems?.map(\.item) == ["Features ghcr.io/example/a:1"])
        #expect(refused.leftOutItems?.first?.reason.contains("${…}") == true)
    }

    @Test("The project's feature lock file is part of what the image is made from, and the tool gets a copy")
    func lockfile() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let unlocked = try definition(project, tool: true).environment
        try project.write(#"{ "features": { "pinned": "one" } }"#, to: ".devcontainer/devcontainer-lock.json")
        let locked = try definition(project, tool: true).environment
        #expect(locked.featureBuild?.lockfilePath == project.url(".devcontainer/devcontainer-lock.json").path)
        #expect(locked.image != unlocked.image)

        let docker = StatefulFakeDocker()
        _ = try await service(docker).buildImage(try #require(DockerImageBuildRequest(environment: locked))).get()
        #expect(docker.lockfiles == [#"{ "features": { "pinned": "one" } }"#])
        // The tool writes to the lock file it finds: that is the copy.
        #expect(try String(contentsOf: project.url(".devcontainer/devcontainer-lock.json"), encoding: .utf8) == #"{ "features": { "pinned": "one" } }"#)

        try project.write(#"{ "features": { "pinned": "two" } }"#, to: ".devcontainer/devcontainer-lock.json")
        #expect(try definition(project, tool: true).environment.image != locked.image)

        // One that leads out of the workspace folder is not read.
        let outside = project.root.deletingLastPathComponent().appendingPathComponent("elsewhere.json")
        try "{}".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: project.url(".devcontainer/devcontainer-lock.json"))
        try FileManager.default.createSymbolicLink(at: project.url(".devcontainer/devcontainer-lock.json"), withDestinationURL: outside)
        let linked = try definition(project, tool: true).environment
        #expect(linked.featureBuild?.lockfilePath == nil)
        #expect(linked.image == unlocked.image)
    }

    // MARK: - Finding the tool

    @Test("The tool is looked for in fixed folders and then on PATH, and never inside the project")
    func locatingTheTool() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-feature-tool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func folder(_ name: String) throws -> String {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        }
        func install(in folder: String) throws -> String {
            let path = folder + "/devcontainer"
            try "#!/bin/sh\n".write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        let (project, fixed, onPath, empty, links) = (
            try folder("project"), try folder("fixed"), try folder("on-path"), try folder("empty"), try folder("links")
        )
        let inProject = try install(in: try folder("project/node_modules/.bin"))
        func locate(path: String, directories: [String]) -> String? {
            DevContainerBuildTool.locate(outside: project, environment: ["PATH": path], directories: directories)
        }

        #expect(locate(path: onPath, directories: [empty]) == nil)
        let installed = try install(in: onPath)
        // A short PATH, as an app opened from the Dock has, still finds a fixed folder.
        let inFixed = try install(in: fixed)
        #expect(locate(path: "/usr/bin:/bin", directories: [empty, fixed]) == inFixed)
        #expect(locate(path: "relative/bin:\(onPath)", directories: [empty]) == installed)
        #expect(locate(path: onPath, directories: [fixed]) == inFixed)

        // The project cannot supply the program ASTRA runs on this Mac.
        #expect(locate(path: (inProject as NSString).deletingLastPathComponent, directories: [empty]) == nil)
        #expect(locate(path: "/usr/bin", directories: [(inProject as NSString).deletingLastPathComponent]) == nil)
        try FileManager.default.createSymbolicLink(atPath: links + "/devcontainer", withDestinationPath: inProject)
        #expect(locate(path: links, directories: [empty]) == nil)
        // Without a workspace folder to stay out of, it is a tool like any other.
        #expect(DevContainerBuildTool.locate(environment: ["PATH": links], directories: [empty]) == links + "/devcontainer")
    }

    // MARK: - The task's container

    @Test("ASTRA builds with the tool and then makes and starts the container itself")
    func astraRunsTheContainer() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let environment = try definition(project, tool: true).environment
        let spec = try specification(environment, folder: project.path)
        let docker = StatefulFakeDocker()
        let steps = Steps()

        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        // The person is told which program builds.
        #expect(steps.all == [.buildingFeatures(tool: Self.tool)])
        // The tool built, once, and did nothing else: no `up`, no `exec`.
        #expect(toolCalls(docker).map(\.first) == ["build"])
        // Docker made and started the container, from the image the tool built.
        let tag = try #require(environment.image)
        let image = try #require(docker.images[tag])
        #expect(docker.containers[spec.containerName]?.image == image.id)
        #expect(docker.containers[spec.containerName]?.isRunning == true)
        #expect(docker.count("create") == 1 && docker.count("start") == 1)

        // The next message finds the image by its name and builds nothing.
        docker.forgetCalls()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)
        #expect(!docker.calls.contains { $0.first == "build" })
    }

    @Test("Installing the tool later gives the task a new container, with the features")
    func installingTheToolLater() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let task = UUID()
        let docker = StatefulFakeDocker()
        docker.images["alpine:3.20"] = .init(id: "sha256:plain")

        let without = try specification(try definition(project, tool: false).environment, folder: project.path, task: task)
        #expect(await prepare(without, on: docker, tool: nil) == nil)
        #expect(docker.containers[without.containerName]?.image == "sha256:plain")
        let earlier = docker.containers[without.containerName]?.labels[WorkspaceContainerSpecification.Label.plan]

        let with = try specification(try definition(project, tool: true).environment, folder: project.path, task: task)
        #expect(with.containerName == without.containerName)
        #expect(await prepare(with, on: docker) == nil)
        #expect(docker.count("create") == 2 && docker.containers.count == 1)
        #expect(docker.containers[with.containerName]?.image != "sha256:plain")
        #expect(docker.containers[with.containerName]?.labels[WorkspaceContainerSpecification.Label.plan] != earlier)
    }

    @Test("When the tool was removed since, nothing is built and the task says what to install")
    func toolRemovedSince() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let spec = try specification(try definition(project, tool: true).environment, folder: project.path)
        let docker = StatefulFakeDocker()

        let problem = await prepare(spec, on: docker, tool: nil)
        #expect(problem?.stopReason == "docker_image_unavailable")
        #expect(problem?.localizedDescription.contains("npm install -g @devcontainers/cli") == true)
        #expect(docker.containers.isEmpty && docker.images.isEmpty)
        #expect(!docker.calls.contains { $0.first == "build" || $0.first == "pull" })
    }

    @Test("The build is never given the credential that is connected to the container")
    func credentialStaysOutOfTheBuild() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let plain = try definition(project, tool: true).environment
        var beside = plain
        beside.setCredentialProjections([.gcpADC()])
        let credential = try #require(beside.effectiveCredentialProjections.first)
        // The same build, whatever is connected.
        #expect(DockerImageBuildRequest(environment: beside) == DockerImageBuildRequest(environment: plain))

        let docker = StatefulFakeDocker()
        #expect(await prepare(try specification(beside, folder: project.path), on: docker) == nil)

        let index = try #require(docker.paths.firstIndex(of: Self.tool))
        let given = docker.calls[index].joined(separator: " ") + docker.definitions.joined()
            + docker.environments[index].map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        for secret in [credential.hostPath, credential.containerPath, "gcloud", "application_default_credentials", "a-token", "a-key"]
            + Array(credential.environment.keys) + Array(Self.secrets.keys) {
            #expect(!given.contains(secret), "\(secret)")
        }
        // It is connected where it belongs: to the container ASTRA makes.
        let created = try #require(docker.calls.first { $0.first == "create" })
        #expect(created.contains { $0.hasPrefix(credential.hostPath + ":") })
        #expect(created.contains("CLOUDSDK_CONFIG"))
    }

    // MARK: - The boundary

    private static let needy = #"""
    [{"id":"ghcr.io/devcontainers/features/docker-in-docker:2","privileged":true,"capAdd":["SYS_ADMIN"],
      "securityOpt":["seccomp=unconfined"],"entrypoint":"/usr/local/share/docker-init.sh",
      "mounts":[{"source":"dind-var-lib-docker","target":"/var/lib/docker","type":"volume"}]},
     {"id":"ghcr.io/devcontainers/features/docker-outside-of-docker:1","postCreateCommand":"echo from the feature",
      "mounts":["source=/var/run/docker.sock,target=/var/run/docker-host.sock,type=bind"]},
     {"id":"ghcr.io/devcontainers/features/git:1"},
     {"remoteUser":"dev","postCreateCommand":"the definition's own"}]
    """#

    @Test("A feature that asks for privileged mode or the Docker socket is installed, gets neither, and is reported")
    func featureNeedsAreReported() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let spec = try specification(try definition(project, tool: true).environment, folder: project.path)
        let docker = StatefulFakeDocker()
        docker.builtLabels = [DevContainerImageMetadata.label: Self.needy]
        let steps = Steps()
        #expect(await prepare(spec, on: docker, steps: steps) == nil)

        guard case .featureNeeds(let needs)? = steps.all.last else {
            Issue.record("nothing was reported: \(steps.all)")
            return
        }
        #expect(steps.all.first == .buildingFeatures(tool: Self.tool))
        #expect(needs.map(\.item) == [
            "Privileged mode", "Added capabilities (SYS_ADMIN)", "Security options (seccomp=unconfined)",
            "Mount at /var/lib/docker", "Start script /usr/local/share/docker-init.sh",
            "Docker socket", "Command postCreateCommand of the feature ghcr.io/devcontainers/features/docker-outside-of-docker:1"
        ])
        #expect(needs[0].reason.contains("docker-in-docker:2") && needs[0].reason.contains("installed and will not work"))
        #expect(needs[5].reason.contains("docker-outside-of-docker:1"))

        // The container is the one ASTRA gives any project.
        let created = try #require(docker.calls.first { $0.first == "create" })
        for refused in ["--privileged", "--cap-add", "--security-opt", "--device", "--pid", "--publish", "-p"] {
            #expect(!created.contains(refused), "\(refused)")
        }
        #expect(created[(try #require(created.firstIndex(of: "--network"))) + 1] == "bridge")
        #expect(created[(try #require(created.firstIndex(of: "--entrypoint"))) + 1] == "sh")
        #expect(!created.contains { $0.contains("docker.sock") || $0.contains("/var/lib/docker") || $0.contains("docker-init") })
        // None of the features' own commands ran, nor their start script.
        #expect(!docker.calls.contains { $0.contains { $0.contains("from the feature") || $0.contains("docker-init") } })
    }

    @Test("The planner's refusals hold for a definition with features")
    func refusals() throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let environment = try definition(project, tool: true).environment
        let task = AgentTask(title: "Run", goal: "Run", workspace: Workspace(name: "App", primaryPath: project.path))
        let base = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/host/claude", arguments: [], currentDirectory: project.path,
            environment: [:], browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, commandPlannedFields: [:]
        )
        func refused(_ change: (inout WorkspaceExecutionEnvironment) -> Void) -> DockerExecutionPlanningError? {
            var changed = environment
            change(&changed)
            guard case .failure(let error) = DockerExecutionPlanner.plan(base: base, environment: changed, task: task, runID: UUID())
            else { return nil }
            return error
        }

        #expect(refused { _ in } == nil)
        #expect(refused { $0.privileged = true } == .privilegedDenied)
        #expect(refused { $0.networkMode = "host" } == .hostNetworkDenied)
        #expect(refused {
            $0.mounts = [.init(hostPath: "/var/run/docker.sock", containerPath: "/s", access: .readWrite, role: .additionalPath)]
        } == .dockerSocketDenied)
        #expect(refused {
            $0.mounts = [.init(hostPath: "/etc", containerPath: "/host-etc", access: .readWrite, role: .additionalPath)]
        } == .forbiddenMount("/etc"))
    }

    @Test("What an image says about itself is read whatever its shape, and an image that says nothing reports nothing")
    func imageMetadata() {
        func needs(_ label: String?) -> [String] {
            DevContainerImageMetadata.unmetNeeds(labels: label.map { [DevContainerImageMetadata.label: $0] }).map(\.item)
        }
        #expect(needs(nil).isEmpty)
        #expect(needs("not json").isEmpty)
        #expect(needs(#"[{"id":"ghcr.io/devcontainers/features/git:1"},{"remoteUser":"dev"}]"#).isEmpty)
        // One entry on its own, as the format also allows; an image's own definition can ask too.
        #expect(needs(#"{"privileged":true,"postCreateCommand":"x"}"#) == ["Privileged mode"])
        #expect(needs(#"[{"id":"a","privileged":false,"capAdd":[],"mounts":[],"entrypoint":""}]"#).isEmpty)
        #expect(needs(#"[{"id":"a","mounts":["type=bind,src=/run/user/501/docker.sock,dst=/x"]}]"#) == ["Docker socket"])
    }

    // MARK: - What the person is told

    @Test("The task says which program builds, and says what a feature lacks once")
    func events() throws {
        let building = WorkspaceContainerPreparationEvent(.buildingFeatures(tool: Self.tool), image: "astra-app:def-1")
        #expect(building.text.contains("dev container features") && building.text.contains(Self.tool))

        let needs = WorkspaceContainerPreparationEvent(
            .featureNeeds([.init(item: "Privileged mode", reason: "Needed by the feature x.")]), image: "astra-app:def-1"
        )
        #expect(needs.text.contains("Privileged mode: Needed by the feature x."))
        let saved = String(decoding: try JSONEncoder().encode(needs), as: UTF8.self)
        #expect(WorkspaceContainerPreparationEvent.visibleText(payload: saved) == needs.text)
        #expect(needs.isRepeated(in: [saved]))
        #expect(!needs.isRepeated(in: [String(decoding: try JSONEncoder().encode(building), as: UTF8.self)]))
    }

    // MARK: - A build that does not finish

    @Test("A build that is cancelled, runs out of time or fails leaves no image under the name and no folder behind")
    func unfinishedBuilds() async throws {
        let project = try ContainerProjectFixture("F10-dev-container-features")
        defer { project.remove() }
        let request = try #require(DockerImageBuildRequest(environment: try definition(project, tool: true).environment))

        let slow = StatefulFakeDocker()
        slow.workTime = .seconds(60)
        let build = service(slow)
        let work = Task { await build.buildImage(request) }
        while toolCalls(slow).isEmpty { await Task.yield() }
        work.cancel()
        #expect(await work.value == .failure(.cancelled))
        #expect(slow.images.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: ((try #require(slow.calls.last))[2] as NSString).deletingLastPathComponent))

        let late = StatefulFakeDocker()
        late.toolResult = RunResult(outcome: .timedOut, stdout: "", stderr: "")
        #expect(await service(late).buildImage(request) == .failure(.timedOut))
        #expect(late.images.isEmpty)

        let broken = StatefulFakeDocker()
        broken.toolResult = RunResult(
            outcome: .exited(code: 1), stdout: #"{"outcome":"error","message":"Feature not found","description":"hello:1"}"# + "\n",
            stderr: "[1 ms] @devcontainers/cli 0.93.0.\n"
        )
        guard case .failure(.failed(let detail)) = await service(broken).buildImage(request) else {
            Issue.record("the failed build did not fail")
            return
        }
        #expect(detail.contains("Feature not found") && detail.contains(Self.tool))
        #expect(broken.images.isEmpty)
    }

    @Test("A real process started as the tool gets the arguments, the folder and only the variables ASTRA chose")
    func standInTool() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-feature-stand-in-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = root.appendingPathComponent("devcontainer").path
        // Writes down what it was started with, then answers as the tool does.
        try """
        #!/bin/sh
        here="$(dirname "$0")"
        { echo "cwd=$(pwd)"; echo "args=$*"; env; } > "$here/started"
        cat "$5" > "$here/definition"
        ls "$TMPDIR" > /dev/null || exit 3
        echo '{"outcome":"success","imageName":["x"]}'
        """.write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)

        let build = DevContainerFeatureBuild(
            image: "astra-app:def-0123456789abcdef",
            features: .init(baseImage: "alpine:3.20", features: #"{"ghcr.io/example/a:1":{}}"#)
        )
        let result = await build.run(tool: tool, docker: runtime(Self.secrets), runner: ProcessBinaryRunner(), timeout: 60)
        #expect(result == .success(DockerImageBuildSummary(image: "astra-app:def-0123456789abcdef")))

        let started = try String(contentsOf: root.appendingPathComponent("started"), encoding: .utf8)
        let lines = started.split(separator: "\n").map(String.init)
        let folder = try #require(lines.first { $0.hasPrefix("cwd=") }).dropFirst(4)
        #expect(lines.contains { $0.hasPrefix("args=build --workspace-folder ") && $0.hasSuffix("/data") })
        #expect(lines.contains("HOME=/Users/me") && lines.contains("HTTPS_PROXY=http://proxy.test:8080"))
        #expect(lines.contains { $0.hasPrefix("TMPDIR=") && $0.hasSuffix("/tmp") })
        for name in Self.secrets.keys { #expect(!lines.contains { $0.hasPrefix(name + "=") }, "\(name)") }
        #expect(!started.contains("a-token") && !started.contains("a-key"))
        // It ran in ASTRA's folder, which is gone, and read ASTRA's definition.
        #expect(folder.contains("astra-feature-build-") && !FileManager.default.fileExists(atPath: String(folder)))
        #expect(try String(contentsOf: root.appendingPathComponent("definition"), encoding: .utf8).contains("ghcr.io/example/a:1"))
    }
}
