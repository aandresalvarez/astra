import Foundation
import SwiftData
import Testing
@testable import ASTRA
import ASTRAModels
import ASTRAPersistence

/// Archive takes a workspace out of the list, stops its work and keeps the
/// rest. Nothing starts in it until a person restores it.
@MainActor
@Suite("Workspace archive", .serialized)
struct WorkspaceArchiveTests {
    @Test("What archiving stops is what the question names")
    func workNamesWhatStops() throws {
        let h = try Harness()
        h.task("Runs", .running)
        h.task("In line", .queued)
        let followedUp = h.task("Finished, with a follow-up", .completed)
        h.task("Finished", .completed)
        h.task("Asks", .pendingUser)
        h.routine("On", .interval)
        h.routine("Off", .interval).isEnabled = false
        try h.context.save()
        _ = try ExecutionRequestSubmissionService.submitFollowUp(message: "And then?", for: followedUp, into: h.context).get()

        #expect(h.coordinator().archiveWork(in: h.workspace) == WorkspaceArchiveWork(runningTasks: 1, waitingTasks: 2, routines: 1))
        #expect(h.coordinator().archiveWork(in: h.other).isEmpty)
    }

    @Test("Archiving stops running and waiting work, and keeps every task")
    func archivingStopsWork() throws {
        let h = try Harness()
        let running = h.task("Runs", .running)
        let run = TaskRun(task: running)
        h.context.insert(run)
        let queued = h.task("In line", .queued)
        let retried = h.task("In line again", .queued)
        let oldRun = TaskRun(task: retried)
        oldRun.status = .failed
        oldRun.completedAt = Date()
        h.context.insert(oldRun)
        let asks = h.task("Asks", .pendingUser)
        let finished = h.task("Finished", .completed)
        try h.context.save()
        let waiting = try ExecutionRequestSubmissionService.submitInitial(for: queued, into: h.context).get()
        let followUp = try ExecutionRequestSubmissionService.submitFollowUp(message: "And then?", for: finished, into: h.context).get()

        #expect(h.coordinator().archiveWorkspace(h.workspace))

        #expect(h.workspace.isArchived)
        #expect(running.status == .cancelled)
        #expect(run.status == .cancelled)
        #expect(queued.status == .cancelled)
        #expect(retried.status == .cancelled)
        #expect(asks.status == .pendingUser)
        #expect(finished.status == .completed)
        #expect(try h.request(waiting.requestID)?.state == .cancelled)
        #expect(try h.request(followUp.requestID)?.state == .cancelled)
        #expect(try TaskTurnRequestRepository.allActiveRequests(in: h.context).isEmpty)
        #expect(h.workspace.tasks.count == 5)
        // Saved, not only in memory.
        #expect(try ModelContext(h.container).fetch(FetchDescriptor<Workspace>()).filter(\.isArchived).map(\.name) == ["Study"])
    }

    @Test("Nothing is accepted or launched in an archived workspace")
    func nothingStartsWhileArchived() async throws {
        let h = try Harness()
        let task = h.task("Finished", .completed)
        let early = h.task("Accepted before", .queued)
        try h.context.save()
        // A request saved by a build that knew no archive.
        let submission = try ExecutionRequestSubmissionService.submitInitial(for: early, into: h.context).get()
        h.workspace.archivedAt = Date()
        try h.context.save()

        #expect(ExecutionRequestSubmissionService.submitFollowUp(message: "More", for: task, into: h.context)
            == .failure(.workspaceArchived))
        #expect(TaskTurnSubmissionService.submit(message: "More", for: task, into: h.context) == .failure(.workspaceArchived))
        #expect(TaskHistoryRead.events(for: task, ofTypes: ["user.message"]).isEmpty)

        await h.queue.processQueue(modelContext: h.context)
        #expect(try h.request(submission.requestID)?.state == .failed)
        #expect(try h.request(submission.requestID)?.terminalReason == WorkspaceArchiveGate.refusalReason)
        #expect(early.runs.isEmpty)
    }

    @Test("An app does nothing in an archived workspace, and leaves no run behind")
    func appsDoNothing() async throws {
        let h = try Harness()
        let app = WorkspaceApp(
            workspaceID: h.workspace.id, logicalID: "list", name: "List", manifestRelativePath: "manifest.json",
            appDirectoryRelativePath: "apps/list", manifestDigest: "digest"
        )
        h.context.insert(app)
        h.workspace.archivedAt = Date()
        try h.context.save()
        let manifest = WorkspaceAppManifest(
            app: WorkspaceAppManifestMetadata(id: "list", name: "List"), permissions: WorkspaceAppPermissions()
        )
        #expect(throws: WorkspaceArchivedError()) {
            try WorkspaceAppActionExecutor().execute(
                actionID: "add", app: app, workspace: h.workspace, manifest: manifest, modelContext: h.context)
        }
        await #expect(throws: WorkspaceArchivedError()) {
            try await WorkspaceAppActionExecutor().executeAsync(
                actionID: "add", app: app, workspace: h.workspace, manifest: manifest, modelContext: h.context)
        }
        #expect(try h.context.fetchCount(FetchDescriptor<WorkspaceAppRun>()) == 0)
    }

    @Test("A routine waits while its workspace is archived, and then runs at its next time")
    func routinesWait() throws {
        let h = try Harness()
        let now = Date()
        let hourly = h.routine("Hourly", .interval, next: now.addingTimeInterval(-600))
        let once = h.routine("Once", .once, next: now.addingTimeInterval(-600))
        let later = h.routine("Later", .once, next: now.addingTimeInterval(86_400))
        let off = h.routine("Off", .interval, next: now.addingTimeInterval(-600))
        off.isEnabled = false
        try h.context.save()
        #expect(h.coordinator().archiveWorkspace(h.workspace))

        let scheduler = TaskScheduler()
        scheduler.checkAndFire(modelContext: h.context, taskQueue: h.queue)
        #expect(h.workspace.tasks.isEmpty)
        #expect(hourly.fireCount == 0)
        #expect(hourly.isEnabled && once.isEnabled)

        #expect(h.coordinator().restoreWorkspace(h.workspace))
        #expect(!h.workspace.isArchived)
        #expect(hourly.isEnabled && hourly.nextFireDate > now)
        #expect(!once.isEnabled)
        #expect(later.isEnabled && later.nextFireDate > now)
        #expect(!off.isEnabled && off.nextFireDate < now)
        scheduler.checkAndFire(modelContext: h.context, taskQueue: h.queue)
        #expect(h.workspace.tasks.isEmpty)
    }

    @Test("An archive that is not saved stops nothing and leaves the workspace in the list")
    func failedSaveArchivesNothing() throws {
        let h = try Harness()
        let task = h.task("In line", .queued)
        try h.context.save()
        let submission = try ExecutionRequestSubmissionService.submitInitial(for: task, into: h.context).get()

        #expect(!h.coordinator { _, _ in false }.archiveWorkspace(h.workspace))
        #expect(!h.workspace.isArchived)
        #expect(task.status == .queued)
        #expect(try h.request(submission.requestID)?.state.isActive == true)

        // The date is saved, and then what waits cannot be cancelled.
        var saves = 0
        #expect(!h.coordinator { _, context in
            saves += 1
            guard saves != 2 else { return false }
            return (try? context.save()) != nil
        }.archiveWorkspace(h.workspace))
        #expect(!h.workspace.isArchived)
        #expect(task.status == .queued)
        #expect(try h.request(submission.requestID)?.state.isActive == true)
        #expect(try ModelContext(h.container).fetch(FetchDescriptor<Workspace>()).allSatisfy { !$0.isArchived })
    }

    @Test("A restore that is not saved keeps the archive and its routines as they were")
    func failedSaveRestoresNothing() throws {
        let h = try Harness()
        let due = Date().addingTimeInterval(-600)
        let once = h.routine("Once", .once, next: due)
        let hourly = h.routine("Hourly", .interval, next: due)
        let archivedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        h.workspace.archivedAt = archivedAt
        try h.context.save()

        #expect(!h.coordinator { _, _ in false }.restoreWorkspace(h.workspace))
        #expect(h.workspace.archivedAt == archivedAt)
        #expect(once.isEnabled && once.nextFireDate == due)
        #expect(hourly.isEnabled && hourly.nextFireDate == due)
    }

    @Test("Archiving twice or restoring one in use changes nothing")
    func repeatsAreHarmless() throws {
        let h = try Harness()
        try h.context.save()
        #expect(h.coordinator().restoreWorkspace(h.workspace))
        let first = Date(timeIntervalSinceReferenceDate: 1_000)
        #expect(h.coordinator().archiveWorkspace(h.workspace, at: first))
        #expect(h.coordinator().archiveWorkspace(h.workspace, at: Date()))
        #expect(h.workspace.archivedAt == first)
    }

    @Test("The folder file keeps the archive, letters and color for recovery; an import comes in use")
    func folderFileKeepsTheArchive() throws {
        let h = try Harness()
        h.workspace.archivedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        h.workspace.tileLetters = "SY"
        h.workspace.tileColorName = "plum"
        try h.context.save()
        let exported = try #require(WorkspaceConfigManager.export(workspace: h.workspace, modelContext: h.context))
        let config = try JSONDecoder().decode(
            WorkspaceConfigManager.WorkspaceConfig.self, from: JSONEncoder().encode(exported)
        )
        #expect(config.archivedAt == h.workspace.archivedAt)

        let second = try Harness()
        let recovered = WorkspaceConfigManager.importWorkspace(
            from: config, modelContext: second.context, scheduleTrustPolicy: .preserveEnabledState,
            taskRecoveryTrustPolicy: .trustedLocalRecovery
        )
        #expect(recovered.archivedAt == h.workspace.archivedAt)
        #expect(recovered.tileLetters == "SY")
        #expect(recovered.tileColorName == "plum")

        let third = try Harness()
        let imported = WorkspaceConfigManager.importWorkspace(from: config, modelContext: third.context)
        #expect(!imported.isArchived)
        #expect(imported.tileLetters == "SY")
    }

    @Test("After a deletion the window goes to a workspace in use")
    func deletionGoesToAWorkspaceInUse() throws {
        let h = try Harness()
        let archived = Workspace(name: "Archived", primaryPath: h.root.appendingPathComponent("archived").path)
        archived.archivedAt = Date()
        h.context.insert(archived)
        try h.context.save()
        let result = h.coordinator().deleteWorkspace(h.workspace, existingWorkspaces: [archived, h.workspace, h.other])
        #expect(result.persisted)
        #expect(result.nextWorkspace?.name == "Other")
    }
}

@MainActor
private final class Harness {
    let root: URL
    let container: ModelContainer
    let context: ModelContext
    let queue = TaskQueue(poolSize: 1)
    let workspace: Workspace
    let other: Workspace

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        container = try ModelContainer(
            for: ASTRASchema.current,
            configurations: [ModelConfiguration(url: root.appendingPathComponent("store.store"))]
        )
        context = container.mainContext
        workspace = Workspace(name: "Study", primaryPath: root.appendingPathComponent("study").path)
        other = Workspace(name: "Other", primaryPath: root.appendingPathComponent("other").path)
        for item in [workspace, other] {
            try FileManager.default.createDirectory(atPath: item.primaryPath, withIntermediateDirectories: true)
            context.insert(item)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func task(_ title: String, _ status: TaskStatus) -> AgentTask {
        let task = AgentTask(title: title, goal: title, workspace: workspace)
        task.status = status
        context.insert(task)
        return task
    }

    @discardableResult
    func routine(_ name: String, _ type: ScheduleType, next: Date = Date().addingTimeInterval(3_600)) -> TaskSchedule {
        let schedule = TaskSchedule(name: name, goal: name, workspace: workspace, scheduleType: type, nextFireDate: next)
        context.insert(schedule)
        return schedule
    }

    func coordinator(
        persist: @escaping @MainActor (Workspace?, ModelContext) -> Bool = { _, context in (try? context.save()) != nil }
    ) -> TaskLifecycleCoordinator {
        TaskLifecycleCoordinator(
            modelContext: context, taskQueue: queue,
            worktreeCleanupStore: TaskWorktreeCleanupStore(directory: root.appendingPathComponent("worktree-cleanup")),
            workspaceDeletionCleanupStore: WorkspaceDeletionCleanupStore(directory: root.appendingPathComponent("deletion-cleanup")),
            persistWorkspaceChange: persist
        )
    }

    func request(_ id: UUID) throws -> TaskTurnRequest? {
        try TaskTurnRequestRepository.request(id: id, in: context)
    }
}
