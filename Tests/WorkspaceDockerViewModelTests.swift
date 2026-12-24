import Foundation
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The container rows of the Environment box, state by state.
@Suite("Container row of the Environment box")
@MainActor
struct WorkspaceDockerViewModelTests {
    private func emptyProject() throws -> ContainerProjectFixture { try ContainerProjectFixture(files: ["notes.txt": "x"]) }

    // MARK: - Which rows there are

    @Test("A folder that defines no container has no row, and Docker is not asked")
    func nothingDefined() async throws {
        let project = try emptyProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        #expect(box.row == nil)
        #expect(box.docker.calls.isEmpty)
    }

    @Test("A project that defines one runs on the Mac until the person chooses", arguments: [
        "F2-one-stage", "F7-dev-container-image", "F8-dev-container-build"
    ])
    func hostByDefault(name: String) async throws {
        let project = try ContainerProjectFixture(name); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        #expect(box.line == "Run new tasks in · Host")
        #expect(box.options == ["Host", "Container"])
        #expect(box.problem == nil)
        #expect(box.docker.calls.isEmpty)
        #expect(box.workspace.activeExecutionEnvironmentJSON == nil)
    }

    @Test("Choosing Container is the only input: the image is built ahead and it is ready")
    func containerPreparesItself() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.workTime = .milliseconds(150)
        await box.open()
        try box.choose("Container")
        #expect(box.line == "Run new tasks in · Container")
        try await box.until("the build") { box.line == "Run new tasks in · Building…" }
        #expect(box.row?.isWorking == true && box.row?.problem == nil)
        try await box.until("the end") { box.line == "Run new tasks in · Container · Ready" }
        #expect(box.row?.isWorking == false)
        // No project code ran: the setup runs in the first task's own container.
        #expect(box.docker.containers.isEmpty)
        #expect(box.docker.commands().isEmpty)
        #expect(!box.docker.calls.contains { ["create", "exec"].contains($0.first ?? "") })
        // Only the check that the image has a shell, with nothing of the project.
        let runs = box.docker.calls.filter { $0.first == "run" }
        #expect(runs.count == 1)
        #expect(runs.allSatisfy { $0.contains("--rm") && $0.contains("none") && !$0.contains("-v") && !$0.contains("--mount") })

        #expect(box.saved.kind == .devcontainer)
        #expect(box.saved.containerWorkingDirectory == "/srv/fixture")
        // Looking again finds it ready and repeats nothing.
        await box.open()
        try await box.until("ready again") { box.line?.hasSuffix("Ready") == true }
        #expect(box.docker.count("build") == 1)
    }

    @Test("A dev container that names an image is downloaded")
    func namedByTheProject() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.workTime = .milliseconds(150)
        await box.open()
        try box.choose("Container")
        try await box.until("the download") { box.line?.hasSuffix("Downloading…") == true }
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true }
        #expect(box.docker.count("build") == 0 && box.docker.count("pull") == 1)
    }

    @Test("A plain Dockerfile takes the folder its image says, and the workspace keeps it")
    func plainDockerfile() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true && box.saved.imageDigest != nil }
        #expect(box.saved.containerWorkingDirectory == "/app")
        #expect(box.row?.details.first { $0.key == "Project folder" }?.value == "/app")
        #expect(!box.saved.awaitsImagePath)
    }

    @Test("Host leaves Docker alone, and the container the workspace used stays one choice away")
    func hostRemembersTheContainer() async throws {
        let project = try emptyProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        #expect(await box.model.useImage(named: "python:3.12") == nil)
        try await box.until("ready") { box.line == "Run new tasks in · Container · Ready" }
        #expect(box.row?.details.first { $0.key == "Image" }?.value == "python:3.12")

        try box.choose("Host")
        #expect(box.saved.isHost)
        #expect(box.line == "Run new tasks in · Host")
        #expect(box.options == ["Host", "Container"])
        box.docker.forgetCalls()
        await box.open()
        #expect(box.docker.calls.isEmpty)
        // New work gets the Mac, and nothing of what is remembered.
        let task = box.task()
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task) == .host)

        try box.choose("Container")
        #expect(box.saved.image == "python:3.12")
    }

    // MARK: - More than one container

    @Test("Two folders that each define one are chosen by name")
    func twoFolders() async throws {
        let first = try ContainerProjectFixture("F2-one-stage"); defer { first.remove() }
        let second = try ContainerProjectFixture("F7-dev-container-image"); defer { second.remove() }
        let box = try ContainerBoxHarness(first.path, additionalPaths: [second.path]); defer { box.cleanup() }
        await box.open()
        #expect(box.options.count == 3)
        #expect(!box.options.contains("Container"))
        let name = try #require(box.options.last)
        try box.choose(name)
        try await box.until("ready") { box.line == "Run new tasks in · \(name) · Ready" }
        #expect(box.saved.sourcePath == second.path)
    }

    @Test("Several dev containers are chosen by name")
    func severalDevContainers() async throws {
        let project = try ContainerProjectFixture(files: [
            ".devcontainer/api/devcontainer.json": #"{"image": "python:3.12"}"#,
            ".devcontainer/web/devcontainer.json": #"{"image": "node:22"}"#
        ])
        defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        #expect(box.options.count == 3 && Set(box.options).count == 3)
    }

    @Test("A container ASTRA cannot run leaves the Mac and says why inside the row", arguments: [
        ["docker-compose.yml": "services:\n  app:\n    image: python:3.12\n"],
        [".devcontainer/devcontainer.json": "{ not json"]
    ])
    func unusableDefinition(files: [String: String]) async throws {
        let project = try ContainerProjectFixture(files: files); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        #expect(box.line == "Run new tasks in · Host")
        #expect(box.options.isEmpty)
        #expect(box.problem == nil)
        let detail = try #require(box.row?.details.first)
        #expect(detail.key == "Not used")
        #expect(detail.note?.isEmpty == false)
    }

    @Test("A Compose project's service is the container, with its services, and another stage of it can be built")
    func composeProject() async throws {
        let project = try ContainerProjectFixture("F11-compose-database"); defer { project.remove() }
        try project.write("FROM alpine:3.20 AS development\nFROM alpine:3.20 AS deployment\n", to: "Dockerfile")
        let compose = try RecordedCompose("F11-compose-database", for: project)
        let box = try ContainerBoxHarness(project.path, compose: compose.reader); defer { box.cleanup() }
        await box.open()
        #expect(box.line == "Run new tasks in · Host" && box.options == ["Host", "Container"])
        try box.choose("Container")
        try await box.until("ready") { box.line == "Run new tasks in · Container · Ready" }
        #expect(box.saved.kind == .dockerCompose)
        #expect(box.row?.details.first { $0.key == "Services" }?.value == "db")
        #expect(box.row?.details.first?.key == "Source")
        #expect(box.row?.details.first?.value.contains("@") == false)
        #expect(box.docker.calls.last { $0.first == "build" }?.contains("development") == true)

        let stages = try #require(box.row?.details.first { $0.key == "Build stage" })
        #expect(stages.value == "development" && stages.choices == ["development", "deployment"])
        let other = "deployment"
        box.model.selectBuildStage(other)
        try await box.until("the other stage") { box.docker.calls.last { $0.first == "build" }?.contains(other) == true }
        try await box.until("ready again") { box.line?.hasSuffix("Ready") == true }
        #expect(box.saved.buildTarget == other && box.saved.companionServices?.map(\.name) == ["db"])
    }

    // MARK: - Drafts and tasks that ran

    @Test("A draft's choice stays with the draft, also when it chooses the Mac")
    func draftChoice() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        // While it downloads the row shows only that, whichever task is open.
        try await box.until("the image") { box.line == "Run new tasks in · Container · Ready" }
        let workspaceJSON = box.workspace.activeExecutionEnvironmentJSON
        let draft = box.task()
        await box.open(draft)
        #expect(box.line?.hasPrefix("Run this draft in · Container") == true)
        try box.choose("Host")
        #expect(box.line == "Run this draft in · Host")
        #expect(DockerExecutionPlanner.resolveEnvironment(for: draft).isHost)
        #expect(box.workspace.activeExecutionEnvironmentJSON == workspaceJSON)
    }

    @Test("A task that ran keeps its place, is not prepared by looking at it, and moves with one choice")
    func pinnedTask() async throws {
        let project = try ContainerProjectFixture("F8-dev-container-build"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        let task = box.task(.completed)
        await box.open(task)
        #expect(box.line == "Pinned to · Host")
        #expect(box.options == ["Host", "Container"])
        try box.choose("Container")
        try await box.until("ready") { box.line == "Pinned to · Container · Ready" }
        #expect(box.workspace.activeExecutionEnvironmentJSON == nil)

        box.docker.images = [:]
        box.docker.forgetCalls()
        await box.open(task)
        try await box.until("the look") { box.line == "Pinned to · Container" }
        #expect(box.docker.count("build") == 0)
    }

    @Test("Changed files rebuild the container for new work, and a task that ran keeps the earlier one")
    func changedDefinition() async throws {
        let project = try ContainerProjectFixture("F2-one-stage"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        try await box.until("ready") { box.saved.imageDigest != nil }
        let earlier = box.saved
        let ran = box.task(.completed)
        let draft = box.task()

        try project.write("FROM debian:stable\nRUN true\n", to: "Dockerfile")
        box.docker.workTime = .milliseconds(150)
        await box.open(draft)
        try await box.until("the rebuild") { box.line == "Run this draft in · Building…" }
        #expect(box.saved.id != earlier.id && box.saved.definitionSource == earlier.definitionSource)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: draft).id == box.saved.id)
        #expect(box.options == ["Host", "Container"])

        await box.open(ran)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: ran).id == earlier.id)
        #expect(box.line?.hasPrefix("Pinned to · Container (earlier version)") == true)
        #expect(box.options == ["Host", "Container", "Container (earlier version)"])
        try box.choose("Container")
        #expect(DockerExecutionPlanner.resolveEnvironment(for: ran).id == box.saved.id)
    }

    // MARK: - Inside the row

    @Test("The expanded row holds the facts: source, image, folder, volumes and what was left out")
    func details() async throws {
        let project = try ContainerProjectFixture("F9-dev-container-boundary"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        let keys = try #require(box.row?.details.map(\.key))
        #expect(keys.first == "Source" && keys.contains("Image") && keys.contains("Project folder") && keys.contains("Left out"))
        #expect(box.row?.details.first?.value == ".devcontainer/devcontainer.json")
        #expect(box.row?.details.filter { $0.key == "Left out" }.allSatisfy { $0.note?.isEmpty == false } == true)
    }

    @Test("Another build stage is another image, and the choice survives a change of files")
    func buildStage() async throws {
        let project = try ContainerProjectFixture("F3-two-stages"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        let stage = try #require(box.row?.details.first { $0.key == "Build stage" })
        #expect(stage.choices.count == 2 && stage.choices.last == stage.value)
        let first = try #require(stage.choices.first)
        let original = box.saved
        box.model.selectBuildStage(first)
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true }
        #expect(box.saved.buildTarget == first && box.saved.image != original.image)
        let build = try #require(box.docker.calls.last { $0.first == "build" })
        #expect(build.contains(first))
        #expect(box.options == ["Host", "Container"])

        let text = try String(contentsOf: project.url("Dockerfile"), encoding: .utf8)
        try project.write(text + "\nRUN true\n", to: "Dockerfile")
        await box.open()
        #expect(box.saved.buildTarget == first)
        #expect(box.saved.definitionSource == original.definitionSource)
    }

    @Test("An unnamed last stage is a choice, and choosing it again builds without a target")
    func unnamedFinalStage() async throws {
        let project = try ContainerProjectFixture(files: [
            "Dockerfile": "FROM node:22 AS development\nWORKDIR /app\nFROM nginx:alpine\nWORKDIR /srv\n"
        ]); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        try box.choose("Container")
        let stage = try #require(box.row?.details.first { $0.key == "Build stage" })
        #expect(stage.choices == ["development", WorkspaceDockerViewModel.finalStage])
        #expect(stage.value == WorkspaceDockerViewModel.finalStage)
        box.model.selectBuildStage("development")
        #expect(box.saved.buildTarget == "development")
        box.model.selectBuildStage(WorkspaceDockerViewModel.finalStage)
        #expect(box.saved.buildTarget == nil)
        try await box.until("ready") { box.line?.hasSuffix("Ready") == true }
        let build = try #require(box.docker.calls.last { $0.first == "build" })
        #expect(!build.contains("--target"))
    }

    // MARK: - An image a person names

    @Test("An image that cannot be used changes nothing and returns the reason")
    func unusableNamedImage() async throws {
        let project = try emptyProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.isDown = true
        await box.open()
        box.model.openImageComposer(for: box.workspace)
        box.model.requestImage(named: "python:3.12", for: box.workspace)
        try await box.until("the answer") { box.model.imageRequests[box.workspace.id]?.isPreparing == false }
        guard case .failed("python:3.12", let reason)? = box.model.imageRequests[box.workspace.id] else {
            Issue.record("The composer lost its reason"); return
        }
        #expect(!reason.isEmpty)
        #expect(box.workspace.activeExecutionEnvironmentJSON == nil && box.row == nil)
        #expect(box.model.showsImageComposer(for: box.workspace))
        box.model.cancelImageRequest(for: box.workspace)
        #expect(box.model.imageRequests.isEmpty && !box.model.showsImageComposer(for: box.workspace))
    }

    @Test("Closing the composer's request during the download changes nothing")
    func cancelledNamedImage() async throws {
        let project = try emptyProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        box.docker.workTime = .seconds(20)
        await box.open()
        box.model.requestImage(named: " python:3.12 ", for: box.workspace)
        try await box.until("the download") { box.docker.count("pull") == 1 }
        #expect(box.model.imageRequests[box.workspace.id] == .preparing("python:3.12"))
        box.model.cancelImageRequest(for: box.workspace)
        #expect(box.model.imageRequests.isEmpty)
        box.docker.workTime = .zero
        try await box.until("another try") {
            box.model.requestImage(named: "python:3.12", for: box.workspace)
            return box.saved.image == "python:3.12"
        }
    }

    @Test("A named image stays one choice away after Host, beside the project's container")
    func namedImageBesideDefinition() async throws {
        let project = try ContainerProjectFixture("F7-dev-container-image"); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        await box.open()
        #expect(await box.model.useImage(named: "python:3.12") == nil)
        await box.open()
        try box.choose("Host")
        #expect(box.saved.isHost)
        #expect(box.options.contains("python:3.12"))
        #expect(box.options.count == 3)
        try box.choose("python:3.12")
        #expect(box.saved.image == "python:3.12")
    }

    @Test("A named image is for new work: a task that ran and another draft keep theirs")
    func namedImageLeavesOthersAlone() async throws {
        let project = try emptyProject(); defer { project.remove() }
        let box = try ContainerBoxHarness(project.path); defer { box.cleanup() }
        let ran = box.task(.completed)
        await box.open(ran)
        #expect(await box.model.useImage(named: "python:3.12") == nil)
        #expect(box.saved.image == "python:3.12")
        #expect(DockerExecutionPlanner.resolveEnvironment(for: ran).isHost)

        let (asked, opened) = (box.task(), box.task())
        await box.open(asked)
        box.docker.workTime = .milliseconds(150)
        async let failure = box.model.useImage(named: "node:22")
        try await box.until("the download") { box.docker.count("pull", "node:22") == 1 }
        box.model.show(box.workspace, selectedTask: opened)
        #expect(await failure == nil)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: asked).image == "node:22")
        #expect(DockerExecutionPlanner.resolveEnvironment(for: opened).image == "python:3.12")
    }
}
