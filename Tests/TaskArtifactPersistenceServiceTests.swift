import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

private func makeTaskArtifactPersistenceContainer() throws -> ModelContainer {
    let schema = ASTRASchema.current
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, migrationPlan: ASTRAMigrationPlan.self, configurations: [config])
}

@Suite("Task Artifact Persistence")
@MainActor
struct TaskArtifactPersistenceServiceTests {
    @Test("reconciliation promotes discovered task output files idempotently")
    func reconciliationPromotesDiscoveredTaskOutputFilesIdempotently() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Create HTML")

        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        let indexPath = (folder as NSString).appendingPathComponent("index.html")
        try "<!doctype html><html><body>Artifact</body></html>".write(
            toFile: indexPath,
            atomically: true,
            encoding: .utf8
        )

        let first = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(for: task, registering: .listed(limit: 1_000), modelContext: context)
        #expect(first.status == .artifactsChanged)
        #expect(first.auditFields["result"] == "artifactsChanged")
        #expect(first.auditFields["created_artifact_count"] == "1")
        #expect(first.auditFields["normalized_artifact_kind_count"] == "0")
        #expect(first.createdArtifacts.map(\.path) == [indexPath])
        #expect(first.createdArtifacts.map(\.kind) == [.html])
        #expect(first.currentArtifacts.map(\.path).contains(indexPath))
        #expect(first.staleArtifacts.isEmpty)
        #expect(first.duplicateArtifacts.isEmpty)
        #expect(task.artifacts.filter { $0.path == indexPath }.count == 1)

        let second = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(for: task, registering: .listed(limit: 1_000), modelContext: context)
        #expect(second.status == .unchanged)
        #expect(second.auditFields["result"] == "unchanged")
        #expect(second.createdArtifacts.isEmpty)
        #expect(second.currentArtifacts.map(\.path).contains(indexPath))
        #expect(second.duplicateArtifacts.isEmpty)
        #expect(task.artifacts.filter { $0.path == indexPath }.count == 1)
    }

    @Test("reconciliation normalizes the kind storage of the rows it reads while preserving unknown kinds")
    func reconciliationNormalizesArtifactKindStorageWhilePreservingUnknownKinds() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Normalize Kinds")

        let htmlPath = (root as NSString).appendingPathComponent("index.html")
        let customPath = (root as NSString).appendingPathComponent("report.custom")
        try "<html></html>".write(toFile: htmlPath, atomically: true, encoding: .utf8)
        try "custom".write(toFile: customPath, atomically: true, encoding: .utf8)
        let html = Artifact(task: task, type: "HTML", path: htmlPath)
        let unknown = Artifact(task: task, type: "Custom.Report", path: customPath)
        let blank = Artifact(task: task, type: "   ", path: customPath, version: 2)
        html.type = "HTML"
        unknown.type = "Custom.Report"
        blank.type = "   "
        context.insert(html)
        context.insert(unknown)
        context.insert(blank)
        task.artifacts.append(contentsOf: [html, unknown, blank])

        // A reconcile reads the rows of the files it is given, not the task's
        // whole list, so the files are listed.
        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            [listedFile(htmlPath), listedFile(customPath)],
            for: task,
            registering: .listed(limit: 1_000),
            modelContext: context
        )

        #expect(summary.createdArtifacts.isEmpty)
        #expect(summary.normalizedArtifactKinds.map(\.id).contains(html.id))
        #expect(summary.normalizedArtifactKinds.map(\.id).contains(unknown.id))
        #expect(summary.normalizedArtifactKinds.map(\.id).contains(blank.id))
        #expect(summary.auditFields["normalized_artifact_kind_count"] == "3")
        #expect(html.kind == .html)
        #expect(unknown.type == "custom.report")
        #expect(blank.kind == .file)
    }

    @Test("reconciliation reports stale and duplicate rows of the files it reads, and no others")
    func reconciliationReportsStaleAndDuplicateArtifactRows() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Repair Artifacts")

        let currentPath = (root as NSString).appendingPathComponent("current.md")
        try "# Current".write(toFile: currentPath, atomically: true, encoding: .utf8)
        let stalePath = (root as NSString).appendingPathComponent("missing.md")
        let first = Artifact(task: task, type: "markdown", path: currentPath, version: 1)
        let duplicate = Artifact(task: task, type: "markdown", path: currentPath, version: 2)
        let stale = Artifact(task: task, type: "markdown", path: stalePath, version: 1)
        // A row of a file the reconcile is not given is not read: not stat'd,
        // and reported neither as current nor as stale.
        let unread = Artifact(task: task, type: "markdown", path: (root as NSString).appendingPathComponent("elsewhere.md"))
        context.insert(first)
        context.insert(duplicate)
        context.insert(stale)
        context.insert(unread)
        task.artifacts.append(contentsOf: [first, duplicate, stale, unread])

        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            [listedFile(currentPath), listedFile(stalePath)],
            for: task,
            registering: .listed(limit: 1_000),
            modelContext: context
        )
        #expect(!summary.currentArtifacts.contains { $0.id == unread.id })
        #expect(!summary.staleArtifacts.contains { $0.id == unread.id })
        #expect(summary.status == .duplicateArtifacts)
        #expect(summary.auditFields["duplicate_artifact_count"] == "1")
        #expect(summary.auditFields["stale_artifact_count"] == "1")
        #expect(summary.createdArtifacts.isEmpty)
        #expect(summary.currentArtifacts.contains { $0.id == first.id })
        #expect(summary.currentArtifacts.contains { $0.id == duplicate.id })
        #expect(summary.staleArtifacts.map(\.id).contains(stale.id))
        #expect(summary.duplicateArtifacts.map(\.id).contains(duplicate.id))
    }

    @Test("file change artifact persistence versions through the shared service")
    func fileChangeArtifactPersistenceVersionsThroughSharedService() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Track Edits")
        let path = (root as NSString).appendingPathComponent("app.swift")
        try "let one = 1".write(toFile: path, atomically: true, encoding: .utf8)

        let write = StoredFileChange(from: FileChange(
            path: path,
            changeType: .write,
            content: "let one = 1",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))
        let edit = StoredFileChange(from: FileChange(
            path: path,
            changeType: .edit,
            content: nil,
            oldString: "let one = 1",
            newString: "let two = 2",
            timestamp: Date()
        ))

        let first = try #require(TaskArtifactPersistenceService.persistFileChangeArtifact(write, for: task, modelContext: context))
        let second = try #require(TaskArtifactPersistenceService.persistFileChangeArtifact(edit, for: task, modelContext: context))

        #expect(write.kind == .write)
        #expect(edit.kind == .edit)
        #expect(first.kind == .swift)
        #expect(second.kind == .swift)
        #expect(first.version == 1)
        #expect(second.version == 2)
        #expect(task.artifacts.filter { $0.path == path }.map(\.version).sorted() == [1, 2])
    }

    @Test("file change artifact persistence skips task runtime diagnostics")
    func fileChangeArtifactPersistenceSkipsTaskRuntimeDiagnostics() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Skip Runtime")
        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()

        let configPath = (folder as NSString).appendingPathComponent(".runtime/docker-client/client-1/config.json")
        let stdoutPath = (folder as NSString).appendingPathComponent("jobs/job-1/stdout.log")
        let reportPath = (folder as NSString).appendingPathComponent("plan.md")
        try FileManager.default.createDirectory(
            atPath: (configPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (stdoutPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "{}".write(toFile: configPath, atomically: true, encoding: .utf8)
        try "log".write(toFile: stdoutPath, atomically: true, encoding: .utf8)
        try "# Plan".write(toFile: reportPath, atomically: true, encoding: .utf8)

        let config = StoredFileChange(from: FileChange(
            path: configPath,
            changeType: .write,
            content: "{}",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))
        let stdout = StoredFileChange(from: FileChange(
            path: stdoutPath,
            changeType: .write,
            content: "log",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))
        let report = StoredFileChange(from: FileChange(
            path: reportPath,
            changeType: .write,
            content: "# Plan",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))

        #expect(TaskArtifactPersistenceService.persistFileChangeArtifact(config, for: task, modelContext: context) == nil)
        #expect(TaskArtifactPersistenceService.persistFileChangeArtifact(stdout, for: task, modelContext: context) == nil)
        #expect(TaskArtifactPersistenceService.persistFileChangeArtifact(report, for: task, modelContext: context)?.path == reportPath)
        #expect(task.artifacts.map(\.path) == [reportPath])
    }

    @Test("deliverable verification promotes discovered artifacts")
    func deliverableVerificationPromotesDiscoveredArtifacts() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Write Report", goal: "Create a report artifact")

        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        let reportPath = (folder as NSString).appendingPathComponent("report.md")
        try "# Report\n\nComplete.".write(toFile: reportPath, atomically: true, encoding: .utf8)

        let result = await TaskDeliverableVerificationService.evaluate(
            task: task,
            run: nil,
            modelContext: context
        )

        #expect(result.evidencePaths.contains(reportPath))
        #expect(task.artifacts.contains { $0.path == reportPath && $0.type == "markdown" })
    }

    /// The generated-files trigger no longer counts `task.artifacts` from a view
    /// body; it hears about new rows from this announcement instead. So every
    /// way the service adds a row must announce it, once per call, and a
    /// reconcile that adds nothing must stay quiet.
    @Test("adding artifact rows announces the change for that task")
    func addingArtifactRowsAnnouncesTheChange() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Refresh Shelf")
        let taskID = task.id
        var announced = 0
        let token = NotificationCenter.default.addObserver(
            forName: .taskArtifactsDidChange,
            object: nil,
            queue: nil
        ) { notification in
            guard (notification.object as? TaskArtifactsChange)?.taskID == taskID else { return }
            announced += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        for name in ["notes.md", "summary.md"] {
            try "# \(name)".write(toFile: (folder as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(for: task, registering: .listed(limit: 1_000), modelContext: context)
        #expect(task.artifacts.count == 2)
        #expect(announced == 1)

        TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(for: task, registering: .listed(limit: 1_000), modelContext: context)
        #expect(announced == 1)

        // The live path: a file change recorded while the run is going.
        let report = StoredFileChange(from: FileChange(
            path: (folder as NSString).appendingPathComponent("report.md"),
            changeType: .write,
            content: "report",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))
        #expect(TaskArtifactPersistenceService.persistFileChangeArtifact(report, for: task, modelContext: context) != nil)
        #expect(announced == 2)
    }

    /// The trigger is built inside a view body, once per keystroke in the task
    /// composer, so it may read neither the artifact rows nor the filesystem:
    /// each row faults through Core Data separately, and the old `isStale`
    /// field was a `fileExists` on top of that. This pins the consequence — a
    /// file deleted behind the app's back moves nothing — so the trade is
    /// deliberate rather than something a later change restores by accident.
    @Test("generated file trigger reads neither artifact rows nor the filesystem")
    func generatedFileTriggerIgnoresRowsAndDisk() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try makeTaskArtifactPersistenceContainer()
        let context = ModelContext(container)
        let task = makeTask(root: root, context: context, title: "Stale Shelf")

        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        let path = (folder as NSString).appendingPathComponent("notes.md")
        try "# Notes".write(toFile: path, atomically: true, encoding: .utf8)
        TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(for: task, registering: .listed(limit: 1_000), modelContext: context)

        let withFile = TaskGeneratedFilesTrigger(task: task, latestRun: nil, artifactsRevision: 1)
        #expect(task.artifacts.contains { $0.path == path })
        try FileManager.default.removeItem(atPath: path)
        // Reconciliation keeps the row for a file that vanished, so nothing is
        // announced and the revision the observer holds stays where it was.
        TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(for: task, registering: .listed(limit: 1_000), modelContext: context)
        #expect(TaskGeneratedFilesTrigger(task: task, latestRun: nil, artifactsRevision: 1) == withFile)
        // A row arriving is the change the trigger still has to catch, and it
        // arrives as a revision.
        #expect(TaskGeneratedFilesTrigger(task: task, latestRun: nil, artifactsRevision: 2) != withFile)
    }

    private func makeTask(
        root: String,
        context: ModelContext,
        title: String,
        goal: String = "Create a standalone artifact"
    ) -> AgentTask {
        let workspace = Workspace(name: title, primaryPath: root)
        let task = AgentTask(title: title, goal: goal, workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        return task
    }

    private func listedFile(_ path: String) -> TaskOutputDiscoveredFile {
        TaskOutputDiscoveredFile(
            path: path,
            relativePath: (path as NSString).lastPathComponent,
            type: URL(fileURLWithPath: path).pathExtension
        )
    }

    private func temporaryRoot() throws -> String {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("astra-artifact-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}
