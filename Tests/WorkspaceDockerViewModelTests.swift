import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

struct WorkspaceDockerViewModelTests {
    @MainActor
    @Test("Container view model never promotes a listed but unresolvable image")
    func viewModelRejectsUnresolvableListedImage() async throws {
        let root = try makeTempDir("docker-viewmodel-unresolvable")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repository = DockerWorkspaceDiscoveryService.generatedImageName(for: root)
        let image = "\(repository):latest"
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([
                DockerImageReference(repository: repository, tag: "latest", imageID: "sha256:abc")
            ])),
            imageReadiness: RecoveryFixedReadiness(readiness: DockerImageReadiness(
                image: image,
                state: .listedButUnresolvable,
                imageID: "sha256:abc",
                detail: "Docker lists \(image), but cannot resolve that tag."
            ))
        )
        viewModel.setWorkspaceForTesting(Workspace(name: "Docker", primaryPath: root))

        await viewModel.refresh()

        #expect(viewModel.runnableCandidates.isEmpty)
        #expect(viewModel.environmentOptions.map(\.title) == ["Host"])
        #expect(viewModel.dockerIssueTitle == "Docker image is not runnable")
        #expect(viewModel.dockerIssueSubtitle?.contains("cannot resolve") == true)
    }

    @MainActor
    @Test("Container view model validates image readiness off the main actor")
    func viewModelValidatesReadinessOffMainActor() async throws {
        let root = try makeTempDir("docker-viewmodel-off-main")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "FROM scratch\n".write(
            toFile: (root as NSString).appendingPathComponent("Dockerfile"),
            atomically: true,
            encoding: .utf8
        )
        let repository = DockerWorkspaceDiscoveryService.generatedImageName(for: root)
        let image = "\(repository):latest"
        let readiness = RecoveryThreadRecordingReadiness(
            result: DockerImageReadiness(image: image, state: .ready, imageID: "sha256:ready", detail: "ready")
        )
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([
                DockerImageReference(repository: repository, tag: "latest", imageID: "sha256:ready")
            ])),
            imageReadiness: readiness
        )
        viewModel.setWorkspaceForTesting(Workspace(name: "Docker", primaryPath: root))

        await viewModel.refresh()

        #expect(await readiness.mainThreadObservations() == [false])
        #expect(viewModel.runnableCandidates.map(\.environment.image) == [image])
    }

    @MainActor
    @Test("Container view model persists the image ID readiness verified, not the stale inventory ID")
    func viewModelPersistsVerifiedImageID() async throws {
        let root = try makeTempDir("docker-viewmodel-verified-id")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repository = DockerWorkspaceDiscoveryService.generatedImageName(for: root)
        let image = "\(repository):latest"
        // The tag is re-pointed between the `docker image ls` inventory pass
        // (sha256:stale) and the exact-reference readiness check (sha256:verified).
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([
                DockerImageReference(repository: repository, tag: "latest", imageID: "sha256:stale")
            ])),
            imageReadiness: RecoveryFixedReadiness(readiness: DockerImageReadiness(
                image: image,
                state: .ready,
                imageID: "sha256:verified",
                detail: "ready"
            ))
        )
        viewModel.setWorkspaceForTesting(Workspace(name: "Docker", primaryPath: root))

        await viewModel.refresh()

        #expect(viewModel.runnableCandidates.map(\.environment.imageDigest) == ["sha256:verified"])
    }

    @MainActor
    @Test("Container view model hides unrelated image failures when a runnable image exists")
    func viewModelHidesUnselectedImageFailure() {
        let broken = DockerWorkspaceCandidate(
            environment: WorkspaceExecutionEnvironment(
                id: "image:broken",
                kind: .dockerImage,
                displayName: "Broken Image",
                image: "astra-broken:latest"
            ),
            isRunnable: false,
            issue: "Docker cannot resolve this image."
        )
        let ready = DockerWorkspaceCandidate(
            environment: WorkspaceExecutionEnvironment(
                id: "image:ready",
                kind: .dockerImage,
                displayName: "Ready Image",
                image: "astra-ready:latest"
            ),
            isRunnable: true,
            issue: nil
        )
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([]))
        )
        viewModel.candidates = [broken, ready]

        #expect(viewModel.dockerIssueTitle == nil)
        #expect(viewModel.dockerIssueSubtitle == nil)
        viewModel.selectedEnvironment = broken.environment
        #expect(viewModel.dockerIssueTitle == "Docker image is not runnable")
    }

    @MainActor
    @Test("Naming an image makes it the workspace's environment and keeps it selectable")
    func namedImageBecomesTheWorkspaceEnvironment() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let preparer = RecordingImagePreparer(result: .success(
            DockerImagePreparationSummary(image: "python:3.12", imageID: "sha256:py", downloaded: true)
        ))
        // No Dockerfile, and the image is not named after the folder: nothing
        // but the person's choice connects it to this workspace.
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([
                DockerImageReference(repository: "python", tag: "3.12", imageID: "sha256:py"),
                DockerImageReference(repository: "unrelated", tag: "latest", imageID: "sha256:other")
            ])),
            imageReadiness: RecoveryFixedReadiness(readiness: DockerImageReadiness(
                image: "python:3.12", state: .ready, imageID: "sha256:py", detail: "ready"
            )),
            imagePreparer: preparer
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        viewModel.setWorkspaceForTesting(workspace)

        let failure = await viewModel.useImage(named: "  python:3.12 ")

        #expect(failure == nil)
        #expect(await preparer.requestedImages() == ["python:3.12"])
        let saved = ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON)
        #expect(saved.kind == .dockerImage)
        #expect(saved.image == "python:3.12")
        #expect(saved.imageDigest == "sha256:py")
        #expect(saved.workspaceCommandsRunInsideContainer)
        #expect(!saved.providerRunsInsideContainer)
        #expect(viewModel.selectedEnvironment.id == saved.id)
        #expect(!viewModel.isPreparingImage)
        #expect(viewModel.environmentOptions.map(\.environment.image) == [nil, "python:3.12"])
        let option = try #require(viewModel.environmentOptions.last)
        #expect(option.isEnabled)
        #expect(option.isSelected)
    }

    @MainActor
    @Test("An image without a tag, named by its ID, stays selectable although Docker's list leaves it out")
    func untaggedImageStaysSelectable() async throws {
        let root = try makeTempDir("docker-viewmodel-untagged-image")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let id = "sha256:" + String(repeating: "a", count: 64)
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([])),
            imageReadiness: RecoveryFixedReadiness(readiness: DockerImageReadiness(
                image: id, state: .ready, imageID: id, detail: "ready"
            )),
            imagePreparer: RecordingImagePreparer(result: .success(
                DockerImagePreparationSummary(image: id, imageID: id, downloaded: false)
            ))
        )
        viewModel.setWorkspaceForTesting(Workspace(name: "Plain", primaryPath: root))

        #expect(await viewModel.useImage(named: id) == nil)

        let option = try #require(viewModel.environmentOptions.last)
        #expect(option.environment.image == id)
        #expect(option.isEnabled && option.isSelected)
    }

    @MainActor
    @Test("An image that cannot be used changes nothing and returns the reason")
    func unusableNamedImageChangesNothing() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image-failed")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([])),
            imagePreparer: RecordingImagePreparer(result: .failure(.noShell("gcr.io/distroless/static")))
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        viewModel.setWorkspaceForTesting(workspace)

        let failure = await viewModel.useImage(named: "gcr.io/distroless/static")

        #expect(failure?.contains("no shell") == true)
        #expect(workspace.activeExecutionEnvironmentJSON == nil)
        #expect(viewModel.selectedEnvironment.isHost)
        #expect(viewModel.environmentOptions.map(\.title) == ["Host"])
        #expect(!viewModel.isPreparingImage)
    }

    @MainActor
    @Test("A composer closed and opened again follows the same download, and can stop it")
    func imageRequestOutlivesTheComposer() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image-remount")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let preparer = RecordingImagePreparer(result: .success(
            DockerImagePreparationSummary(image: "python:3.12", imageID: "sha256:py", downloaded: true)
        ))
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([])), imagePreparer: preparer
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        let other = Workspace(name: "Other", primaryPath: root)
        viewModel.setWorkspaceForTesting(workspace)
        viewModel.openImageComposer(for: workspace)
        let (reached, isReached) = AsyncStream<Void>.makeStream()
        await preparer.whilePreparing {
            // What a composer opened during the download reads.
            #expect(viewModel.imageRequests[workspace.id] == .preparing("python:3.12"))
            #expect(viewModel.showsImageComposer(for: workspace) && !viewModel.showsImageComposer(for: other))
            viewModel.cancelImageRequest(for: workspace)
            isReached.finish()
        }

        viewModel.requestImage(named: " python:3.12 ", for: workspace)
        for await _ in reached {}
        while viewModel.isPreparingImage { await Task.yield() }

        #expect(workspace.activeExecutionEnvironmentJSON == nil)
        #expect(viewModel.imageRequests.isEmpty && !viewModel.showsImageComposer(for: workspace))

        await preparer.whilePreparing {}
        viewModel.openImageComposer(for: workspace)
        viewModel.requestImage(named: "python:3.12", for: workspace)
        while viewModel.imageRequests[workspace.id] != nil { await Task.yield() }
        #expect(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON).image == "python:3.12")
        #expect(!viewModel.showsImageComposer(for: workspace))
    }

    @MainActor
    @Test("A failed request keeps its reason until the person tries again or closes it")
    func failedImageRequestKeepsItsReason() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image-failure")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([])),
            imagePreparer: RecordingImagePreparer(result: .failure(.cliMissing))
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        viewModel.setWorkspaceForTesting(workspace)
        viewModel.openImageComposer(for: workspace)
        viewModel.requestImage(named: "python:3.12", for: workspace)
        while viewModel.imageRequests[workspace.id]?.isPreparing == true { await Task.yield() }

        let reason = DockerImagePreparationError.cliMissing.localizedDescription
        #expect(viewModel.imageRequests[workspace.id] == .failed(image: "python:3.12", reason: reason))
        #expect(viewModel.showsImageComposer(for: workspace))
        viewModel.cancelImageRequest(for: workspace)
        #expect(viewModel.imageRequests.isEmpty && !viewModel.showsImageComposer(for: workspace))
    }

    @MainActor
    @Test("A task that already ran keeps its environment when the workspace gets a named image")
    func namedImageLeavesAPinnedTaskAlone() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image-pinned")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([
                DockerImageReference(repository: "python", tag: "3.12", imageID: "sha256:py")
            ])),
            imageReadiness: RecoveryFixedReadiness(readiness: DockerImageReadiness(
                image: "python:3.12", state: .ready, imageID: "sha256:py", detail: "ready"
            )),
            imagePreparer: RecordingImagePreparer(result: .success(
                DockerImagePreparationSummary(image: "python:3.12", imageID: "sha256:py", downloaded: false)
            ))
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        let task = AgentTask(title: "Done", goal: "Done", workspace: workspace)
        task.status = .completed
        let pinned = ExecutionEnvironmentStore.encodeSnapshot(.host)
        task.executionEnvironmentSnapshotJSON = pinned
        viewModel.setWorkspaceForTesting(workspace, selectedTask: task)

        let failure = await viewModel.useImage(named: "python:3.12")

        #expect(failure == nil)
        #expect(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON).image == "python:3.12")
        #expect(task.executionEnvironmentSnapshotJSON == pinned)
        #expect(viewModel.selectedEnvironment.isHost)
        #expect(viewModel.statusMessage == "New tasks will run in python:3.12")
    }

    @MainActor
    @Test("Opening another draft during the download leaves that draft's environment alone")
    func namedImageFollowsTheDraftThatAsked() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image-navigation")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let preparer = RecordingImagePreparer(result: .success(
            DockerImagePreparationSummary(image: "python:3.12", imageID: "sha256:py", downloaded: true)
        ))
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([])), imagePreparer: preparer
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        let asked = AgentTask(title: "Asked", goal: "Asked", workspace: workspace)
        let opened = AgentTask(title: "Opened", goal: "Opened", workspace: workspace)
        asked.status = .draft
        opened.status = .draft
        let own = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:node:22", kind: .dockerImage, displayName: "node:22", image: "node:22"
        ))
        opened.executionEnvironmentSnapshotJSON = own
        viewModel.setWorkspaceForTesting(workspace, selectedTask: asked)
        await preparer.whilePreparing { viewModel.setWorkspaceForTesting(workspace, selectedTask: opened) }

        let failure = await viewModel.useImage(named: "python:3.12")

        #expect(failure == nil)
        #expect(opened.executionEnvironmentSnapshotJSON == own)
        #expect(viewModel.selectedEnvironment.image == "node:22")
        #expect(ExecutionEnvironmentStore.decode(asked.executionEnvironmentSnapshotJSON).image == "python:3.12")
        #expect(ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON).image == "python:3.12")
    }

    @MainActor
    @Test("A named image Docker no longer has stays visible but cannot be picked")
    func removedNamedImageIsNotSelectable() async throws {
        let root = try makeTempDir("docker-viewmodel-named-image-removed")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let viewModel = WorkspaceDockerViewModel(
            imageInventory: RecoveryImageInventory(result: .success([])),
            imageReadiness: RecoveryFixedReadiness(readiness: DockerImageReadiness(
                image: "python:3.12", state: .missing, imageID: nil, detail: "not loaded on this Mac"
            ))
        )
        let workspace = Workspace(name: "Plain", primaryPath: root)
        workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(WorkspaceExecutionEnvironment(
            id: "image:python:3.12", kind: .dockerImage, displayName: "python:3.12", image: "python:3.12"
        ))
        viewModel.setWorkspaceForTesting(workspace)

        await viewModel.refresh()

        #expect(viewModel.runnableCandidates.isEmpty)
        let option = try #require(viewModel.environmentOptions.first { $0.environment.image == "python:3.12" })
        #expect(!option.isEnabled)
    }

    @MainActor
    @Test("The credential has one row, the button that connects and disconnects it")
    func credentialHasOneRow() throws {
        let root = try makeTempDir("docker-viewmodel-credential-row")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let environment = WorkspaceExecutionEnvironment(
            id: "image:credential-row", kind: .dockerImage, displayName: "Test Image", sourcePath: root, image: "astra/test:latest"
        )
        let workspace = Workspace(name: "Docker", primaryPath: root)
        workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment)
        let viewModel = WorkspaceDockerViewModel(imageInventory: RecoveryImageInventory(result: .success([])))
        viewModel.setWorkspaceForTesting(workspace)

        #expect(viewModel.shouldShowCredentialProjectionRow)
        #expect(viewModel.runtimeContractRows.map(\.id) == ["provider", "workspace-commands", "host-capabilities"])
        #expect(!viewModel.runtimeContractRows.map(\.title).contains(viewModel.credentialProjectionTitle))
    }

    private func makeTempDir(_ name: String) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}

private struct RecoveryImageInventory: DockerImageInventoryListing {
    let result: Result<[DockerImageReference], DockerImageInventoryError>
    func listLoadedImages() async -> Result<[DockerImageReference], DockerImageInventoryError> { result }
}

private struct RecoveryFixedReadiness: DockerImageReadinessChecking {
    let readiness: DockerImageReadiness
    func checkImageReadiness(_ image: String) async -> DockerImageReadiness { readiness }
}

private actor RecoveryThreadRecordingReadiness: DockerImageReadinessChecking {
    private let result: DockerImageReadiness
    private var observations: [Bool] = []

    init(result: DockerImageReadiness) {
        self.result = result
    }

    func mainThreadObservations() -> [Bool] { observations }

    func checkImageReadiness(_ image: String) async -> DockerImageReadiness {
        observations.append(recoveryThreadIsMain())
        return result
    }
}

private func recoveryThreadIsMain() -> Bool { Thread.isMainThread }

private actor RecordingImagePreparer: DockerImagePreparing {
    private let result: Result<DockerImagePreparationSummary, DockerImagePreparationError>
    private var images: [String] = []
    private var duringPreparation: (@MainActor @Sendable () -> Void)?

    init(result: Result<DockerImagePreparationSummary, DockerImagePreparationError>) {
        self.result = result
    }

    func whilePreparing(_ action: @escaping @MainActor @Sendable () -> Void) { duringPreparation = action }

    func requestedImages() -> [String] { images }

    func prepareImage(
        _ image: String
    ) async -> Result<DockerImagePreparationSummary, DockerImagePreparationError> {
        images.append(image)
        await duringPreparation?()
        return result
    }
}
