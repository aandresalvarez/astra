import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The Environment box for a project that defines its own container.
@Suite("Container definitions in the Environment box")
@MainActor
struct WorkspaceDockerDefinitionViewModelTests {
    private actor Docker: DockerImageInventoryListing, DockerImageBuilding, DockerImagePreparing {
        private var images: [String]
        private let unavailable: Set<String>
        private(set) var builds: [DockerImageBuildRequest] = []
        private(set) var downloads: [String] = []
        private var meanwhile: (@MainActor @Sendable () -> Void)?

        init(images: [String] = [], unavailable: Set<String> = []) {
            self.images = images
            self.unavailable = unavailable
        }

        func whilePreparing(_ action: @escaping @MainActor @Sendable () -> Void) { meanwhile = action }

        func listLoadedImages() async -> Result<[DockerImageReference], DockerImageInventoryError> {
            .success(images.map {
                let parts = $0.split(separator: ":").map(String.init)
                return DockerImageReference(repository: parts[0], tag: parts.count > 1 ? parts[1] : "latest", imageID: "sha256:\($0.count)")
            })
        }

        func buildImage(_ request: DockerImageBuildRequest) async -> Result<DockerImageBuildSummary, DockerImageBuildError> {
            builds.append(request)
            await meanwhile?()
            images.append(request.image)
            return .success(DockerImageBuildSummary(image: request.image))
        }

        func prepareImage(_ image: String) async -> Result<DockerImagePreparationSummary, DockerImagePreparationError> {
            downloads.append(image)
            await meanwhile?()
            if unavailable.contains(image) { return .failure(.noShell(image)) }
            images.append(image)
            return .success(DockerImagePreparationSummary(image: image, imageID: "sha256:\(image.count)", downloaded: true))
        }
    }

    private struct FailingCheck: DockerImageReadinessChecking {
        var state = DockerImageReadinessState.listedButUnresolvable
        func checkImageReadiness(_ image: String) async -> DockerImageReadiness {
            DockerImageReadiness(image: image, state: state, imageID: nil, detail: "Docker cannot open this image.")
        }
    }

    private struct WorkspaceAnswer: DockerImageWorkspacePathResolving {
        var answer: DockerImageWorkspace?
        func workspace(inImage image: String) async -> DockerImageWorkspace? { answer }
    }

    private func viewModel(_ docker: Docker, path: String = "/workspace") -> WorkspaceDockerViewModel {
        WorkspaceDockerViewModel(
            imageInventory: docker, imageBuilder: docker, imagePreparer: docker,
            workspacePathResolver: FixedWorkspacePathResolver(path: path)
        )
    }

    private func image(_ project: ContainerProjectFixture) throws -> String {
        try #require(ContainerDefinitionResolver.definitions(folder: project.path, title: "").first?.environment.image)
    }

    @Test("Building a dev container selects it with its own path, not the bare image")
    func buildSelectsTheDefinition() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let docker = Docker()
        let model = viewModel(docker)
        let workspace = Workspace(name: "App", primaryPath: project.path)
        model.setWorkspaceForTesting(workspace)

        await model.refresh()
        #expect(model.setupVerb == "Build")
        #expect(model.detectedSummary == nil)
        #expect(model.buildCommand?.contains("--target 'development'") == true)
        await model.buildWorkspaceImage()

        #expect(await docker.builds.map(\.target) == ["development"])
        let saved = ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)
        #expect(saved.kind == .devcontainer)
        #expect(saved.containerWorkingDirectory == "/srv/fixture")
        #expect(saved.namedVolumes?.count == 2)
        #expect(model.statusMessage == "Image built and selected")
        // The image exists once in the list, as the definition that made it.
        #expect(model.runnableCandidates.map(\.environment.kind) == [.devcontainer])
    }

    @Test("A dev container that names an image is downloaded, never built")
    func namedImageIsDownloaded() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image")
        defer { project.remove() }
        let docker = Docker()
        let model = viewModel(docker)
        let workspace = Workspace(name: "App", primaryPath: project.path)
        model.setWorkspaceForTesting(workspace)

        await model.refresh()
        #expect(model.setupVerb == "Download")
        #expect(model.buildCommand == nil)
        #expect(model.setupActionTitle == "Download workspace image")
        await model.buildWorkspaceImage()

        #expect(await docker.builds.isEmpty)
        #expect(await docker.downloads == ["python:3.12-slim"])
        let saved = ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)
        #expect(saved.image == "python:3.12-slim")
        #expect(saved.containerWorkingDirectory == "/workspaces/F7-dev-container-image")
        #expect(!model.isPreparingSetupImage)
    }

    @Test("Opening another draft meanwhile leaves that draft's environment alone", arguments: [
        "F7-dev-container-image", "F8-dev-container-build"
    ])
    func anotherDraftIsNotMoved(name: String) async throws {
        let project = try ContainerProjectFixture(name)
        defer { project.remove() }
        let docker = Docker()
        let model = viewModel(docker)
        let workspace = Workspace(name: "App", primaryPath: project.path)
        let asked = AgentTask(title: "Asked", goal: "Asked", workspace: workspace)
        let opened = AgentTask(title: "Opened", goal: "Opened", workspace: workspace)
        asked.status = .draft
        opened.status = .draft
        model.setWorkspaceForTesting(workspace, selectedTask: asked)
        await model.refresh()
        await docker.whilePreparing { model.setWorkspaceForTesting(workspace, selectedTask: opened) }

        await model.buildWorkspaceImage()

        #expect(ExecutionEnvironmentStore.decode(opened.executionEnvironmentSnapshotJSON).isHost)
        #expect(!model.isPreparingSetupImage)
    }

    @Test("A plain Dockerfile takes the folder its image says")
    func dockerfilePathComesFromTheImage() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let model = viewModel(Docker(images: [try image(project)]), path: "/srv/app")
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.runnableCandidates.map(\.environment.containerWorkingDirectory) == ["/srv/app"])
    }

    @Test("Files edited after the rows were drawn are read again before the build")
    func buildReadsTheFilesAgain() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let docker = Docker()
        let model = viewModel(docker)
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))
        await model.refresh()
        let drawn = try #require(model.setupImage)

        try project.write("FROM alpine:3.20\nRUN true\n", to: "Dockerfile")
        await model.buildWorkspaceImage()

        let built = await docker.builds.map(\.image)
        #expect(built == [try image(project)])
        #expect(built != [drawn])
    }

    @Test("A saved definition whose files changed keeps its own image and stays selectable")
    func savedDefinitionOutlivesAnEdit() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let docker = Docker()
        let model = viewModel(docker, path: "/srv/app")
        let workspace = Workspace(name: "App", primaryPath: project.path)
        model.setWorkspaceForTesting(workspace)
        await model.refresh()
        await model.buildWorkspaceImage()
        let saved = ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)

        try project.write("FROM alpine:3.20\nRUN true\n", to: "Dockerfile")
        await model.refresh()

        #expect(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON) == saved)
        let option = try #require(model.environmentOptions.first { $0.environment.id == saved.id })
        #expect(option.isEnabled)
        #expect(option.isSelected)
        // The edited one is not on this Mac yet; the saved one says it is older.
        #expect(option.title.hasSuffix("(earlier version)"))
        #expect(model.setupImage == (try image(project)))
    }

    @Test("A saved definition is never built again from files that now say something else")
    func savedDefinitionIsNotRebuilt() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build")
        defer { project.remove() }
        let docker = Docker()
        let model = viewModel(docker)
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))
        await model.refresh()
        await model.buildWorkspaceImage()
        #expect(await docker.builds.count == 1)

        // Broken while being edited, with the Dockerfile changed too.
        try project.write("{", to: ".devcontainer/devcontainer.json")
        try project.write("FROM alpine:3.20\n", to: "docker/Dockerfile")
        await model.buildWorkspaceImage()
        await model.refresh()

        #expect(model.setupCandidate == nil)
        #expect(await docker.builds.count == 1)
        #expect(model.runnableCandidates.count == 1)
    }

    @Test("A definition whose image cannot be had does not hide the next one")
    func failedDefinitionGivesItsTurn() async throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer/devcontainer.json": #"{ "image": "registry.example/private:1" }"#,
            ".devcontainer/python/devcontainer.json": #"{ "name": "Python", "image": "python:3.12" }"#
        ])
        defer { project.remove() }
        let docker = Docker(unavailable: ["registry.example/private:1"])
        let model = viewModel(docker)
        let workspace = Workspace(name: "App", primaryPath: project.path)
        model.setWorkspaceForTesting(workspace)
        await model.refresh()
        #expect(model.setupImage == "registry.example/private:1")

        await model.buildWorkspaceImage()
        #expect(model.errorMessage != nil)
        #expect(model.setupImage == "python:3.12")
        await model.buildWorkspaceImage()
        #expect(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON).image == "python:3.12")
        // The first can be tried again.
        #expect(model.setupImage == "registry.example/private:1")
    }

    @Test("An image Docker lists but cannot use says so, not that it is missing", arguments: [
        "F2-one-stage", "F8-dev-container-build"
    ])
    func failedImageCheckIsShown(name: String) async throws {
        let project = try ContainerProjectFixture(name)
        defer { project.remove() }
        let docker = Docker(images: [try image(project)])
        let model = WorkspaceDockerViewModel(
            imageInventory: docker, imageReadiness: FailingCheck(), imageBuilder: docker, imagePreparer: docker
        )
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.runnableCandidates.isEmpty)
        #expect(model.dockerIssueTitle == "Docker image is not runnable")
        #expect(model.dockerIssueSubtitle == "Docker cannot open this image.")
        #expect(model.setupActionHelp.hasPrefix("Docker cannot open this image.\n"))
    }

    @Test("An image that cannot run commands is not offered after it is here", arguments: [
        (name: "F2-one-stage", answer: DockerImageWorkspace?.none, reason: "could not start"),
        (name: "F2-one-stage", answer: .noShell, reason: "has no shell"),
        (name: "F7-dev-container-image", answer: .noShell, reason: "has no shell"),
        (name: "F8-dev-container-build", answer: .noShell, reason: "has no shell")
    ])
    func unusableImageIsShown(name: String, answer: DockerImageWorkspace?, reason: String) async throws {
        let project = try ContainerProjectFixture(name)
        defer { project.remove() }
        let docker = Docker(images: [try image(project)])
        let model = WorkspaceDockerViewModel(
            imageInventory: docker, imageBuilder: docker, imagePreparer: docker,
            workspacePathResolver: WorkspaceAnswer(answer: answer)
        )
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.runnableCandidates.isEmpty)
        #expect(model.dockerIssueSubtitle?.contains(reason) == true)
    }

    @Test("A definition whose built image cannot be used gives its turn to the next one")
    func unusableImageYields() async throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer/a/devcontainer.json": #"{ "name": "A", "build": { "dockerfile": "Dockerfile" } }"#,
            ".devcontainer/a/Dockerfile": "FROM scratch\n",
            ".devcontainer/b/devcontainer.json": #"{ "name": "B", "build": { "dockerfile": "Dockerfile" } }"#,
            ".devcontainer/b/Dockerfile": "FROM alpine:3.20\n"
        ])
        defer { project.remove() }
        let docker = Docker()
        let model = WorkspaceDockerViewModel(
            imageInventory: docker, imageBuilder: docker, imagePreparer: docker,
            workspacePathResolver: WorkspaceAnswer(answer: .noShell)
        )
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))
        await model.refresh()

        // With both tried, the one tried longest ago is next, so an edit to the
        // file or to Docker gives either another chance.
        for _ in 0..<4 { await model.buildWorkspaceImage() }

        let built = await docker.builds.map { URL(fileURLWithPath: $0.dockerfilePath).deletingLastPathComponent().lastPathComponent }
        #expect(built == ["a", "b", "a", "b"])
    }

    @Test("A saved definition whose image has no shell is not offered")
    func savedDefinitionWithoutAShell() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let workspace = Workspace(name: "App", primaryPath: project.path)
        let saved = try #require(ContainerDefinitionResolver.definitions(folder: project.path, title: "App").first?.environment)
        workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(saved)
        try project.write("FROM alpine:3.20\nRUN true\n", to: "Dockerfile")
        let docker = Docker(images: [try #require(saved.image)])
        let model = WorkspaceDockerViewModel(
            imageInventory: docker, imageBuilder: docker, imagePreparer: docker,
            workspacePathResolver: WorkspaceAnswer(answer: .noShell)
        )
        model.setWorkspaceForTesting(workspace)

        await model.refresh()

        #expect(model.runnableCandidates.isEmpty)
        #expect(model.candidates.first { $0.id == saved.id }?.issue?.contains("no shell") == true)
    }

    @Test("A dev container that names an image by its ID is selected once it is ready", arguments: ["sha256:", ""])
    func imageNamedByID(prefix: String) async throws {
        let image = prefix + String(repeating: "5b", count: 32)
        let project = try ContainerProjectFixture(files: [".devcontainer.json": #"{ "image": "\#(image)" }"#])
        defer { project.remove() }
        // Docker lists names, never IDs.
        let model = viewModel(Docker())
        let workspace = Workspace(name: "App", primaryPath: project.path)
        model.setWorkspaceForTesting(workspace)

        await model.refresh()

        #expect(model.runnableCandidates.map(\.environment.image) == [image])
    }

    @Test("An image that was never built is offered as a build, not as a problem")
    func missingImageIsNotAProblem() async throws {
        let project = try ContainerProjectFixture("F2-one-stage")
        defer { project.remove() }
        let model = viewModel(Docker())
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.dockerIssueTitle == nil)
        #expect(model.setupVerb == "Build")
    }

    @Test("An image named by its digest is offered as a download until it is here")
    func missingDigestIsNotAProblem() async throws {
        let digest = "alpine@sha256:" + String(repeating: "a", count: 64)
        let project = try ContainerProjectFixture(files: [".devcontainer.json": "{ \"image\": \"\(digest)\" }"])
        defer { project.remove() }
        let docker = Docker()
        let model = WorkspaceDockerViewModel(
            imageInventory: docker, imageReadiness: FailingCheck(state: .missing), imageBuilder: docker, imagePreparer: docker
        )
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.dockerIssueTitle == nil)
        #expect(model.setupVerb == "Download")
        #expect(model.setupActionHelp.hasPrefix("Download \(digest)"))
    }

    @Test("A Dockerfile ASTRA cannot read says why")
    func unreadableDockerfileExplainsItself() async throws {
        let project = try ContainerProjectFixture(files: ["notes.txt": "x"])
        defer { project.remove() }
        try FileManager.default.createSymbolicLink(
            atPath: project.url("Dockerfile").path, withDestinationPath: "/etc/hosts"
        )
        let model = viewModel(Docker())
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.setupCandidate == nil)
        #expect(model.detectedSummary == "Detected Dockerfile")
        #expect(model.detectedHelp.contains("could not read Dockerfile"))
    }

    @Test("A definition ASTRA cannot run says why instead of offering a build")
    func unusableDefinitionExplainsItself() async throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer.json": #"{ "dockerComposeFile": "compose.yaml", "service": "app" }"#
        ])
        defer { project.remove() }
        let model = viewModel(Docker())
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        #expect(model.setupCandidate == nil)
        #expect(model.detectedSummary == "Detected Dev Container")
        #expect(model.detectedHelp.contains("names a Compose file that is not there"))

        // With the file there, what is missing is the plugin that reads it.
        try project.write("services:\n  app:\n    image: alpine:3.20\n", to: "compose.yaml")
        await model.refresh()
        #expect(model.setupCandidate == nil)
        #expect(model.detectedHelp.contains("Install Docker Compose"))
    }

    @Test("A Compose project is offered with its service's image, and built when the service builds")
    func composeProject() async throws {
        let project = try ContainerProjectFixture("F11-compose-database")
        defer { project.remove() }
        let compose = try RecordedCompose("F11-compose-database", for: project)
        let docker = Docker()
        let model = WorkspaceDockerViewModel(
            imageInventory: docker, imageBuilder: docker, imagePreparer: docker,
            workspacePathResolver: FixedWorkspacePathResolver(path: "/workspace"), composeReader: compose.reader
        )
        model.setWorkspaceForTesting(Workspace(name: "App", primaryPath: project.path))

        await model.refresh()

        let candidate = try #require(model.setupCandidate)
        #expect(candidate.environment.kind == .dockerCompose)
        #expect(candidate.environment.companionServices?.map(\.name) == ["db"])
        #expect(model.buildRequest?.target == "development")
        #expect(model.setupActionSubtitle.hasSuffix("from this project's Compose file."))
    }
}
