import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

private final class OutputFolderProbeFileManager: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private var mainThreadProbes = 0
    private var probes = 0
    var mainThreadProbeCount: Int { lock.withLock { mainThreadProbes } }
    var probeCount: Int { lock.withLock { probes } }
    override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        lock.withLock {
            probes += 1
            if Thread.isMainThread { mainThreadProbes += 1 }
        }
        return FileManager.default.fileExists(atPath: path, isDirectory: isDirectory)
    }
}

@Suite("The file tree reads a task's legacy output folders off the main actor")
@MainActor
struct TaskRelatedOutputFoldersReaderTests {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func temporaryWorkspace() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-legacy-output-reader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A folder `tasks/<name>` in the workspace, and its path as the scan reports it.
    private func folder(_ name: String, in root: URL) throws -> String {
        let url = root.appendingPathComponent("tasks/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.standardizedFileURL.path
    }

    /// The scan with a fresh context and away from the main actor, as the file tree runs it.
    private func folders(
        for request: TaskRelatedOutputFoldersReader.Request, in container: ModelContainer,
        probe: OutputFolderProbeFileManager = OutputFolderProbeFileManager()
    ) async throws -> [String] {
        try await Task.detached {
            try TaskRelatedOutputFoldersReader.folders(
                for: request, modelContext: ModelContext(container), fileManager: probe)
        }.value
    }

    @Test("Saved and unsaved rows give the same folders and roots as the main-actor scan")
    func offMainReadMatchesMainActorScan() async throws {
        let root = try temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        var folders: [String: String] = [:]
        for name in ["TITLE01", "GOAL002", "INPUT03", "ACCEPT4", "ARTSAVED", "ARTNEW1", "ARTMOVED",
                     "RUNSAVED", "RUNEDIT1", "RUNNEW01", "RUNGONE1", "ARTGONE1", "OTHER001"] {
            folders[name] = try folder(name, in: root)
        }
        let container = try makeContainer()
        let context = container.mainContext
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Legacy", primaryPath: root.path)
        let task = AgentTask(title: "See \(folders["TITLE01"]!)/report.md", goal: "Use \(folders["GOAL002"]!)",
            workspace: workspace)
        task.inputs = ["\(folders["INPUT03"]!)/data.csv"]
        task.acceptanceCriteria = ["Writes into \(folders["ACCEPT4"]!)"]
        // The task's own legacy folder is always a candidate.
        let ownLegacy = URL(fileURLWithPath: WorkspaceFileLayout.legacyTaskFolder(
            workspacePath: root.path, taskID: task.id)).standardizedFileURL.path
        try FileManager.default.createDirectory(atPath: ownLegacy, withIntermediateDirectories: true)
        let other = AgentTask(title: "Other", goal: "Other", workspace: workspace)
        context.insert(workspace); context.insert(task); context.insert(other)

        let savedRun = TaskRun(task: task)
        savedRun.appendFileChange(StoredFileChange(path: "\(folders["RUNSAVED"]!)/a.txt", changeType: "Write"))
        let editedRun = TaskRun(task: task)
        let goneRun = TaskRun(task: task)
        goneRun.appendFileChange(StoredFileChange(path: "\(folders["RUNGONE1"]!)/b.txt", changeType: "Write"))
        let movedArtifact = Artifact(task: task, type: "markdown", path: "\(root.path)/notes.md")
        let goneArtifact = Artifact(task: task, type: "markdown", path: "\(folders["ARTGONE1"]!)/c.md")
        context.insert(savedRun); context.insert(editedRun); context.insert(goneRun)
        context.insert(Artifact(task: task, type: "markdown", path: "\(folders["ARTSAVED"]!)/d.md"))
        context.insert(movedArtifact); context.insert(goneArtifact)
        context.insert(Artifact(task: other, type: "markdown", path: "\(folders["OTHER001"]!)/e.md"))
        try context.save()

        // Unsaved: a new change on a saved run, a new run, a moved and a new
        // artifact, a deleted run and artifact.
        editedRun.appendFileChange(StoredFileChange(path: "\(folders["RUNEDIT1"]!)/f.txt", changeType: "Edit"))
        let newRun = TaskRun(task: task)
        newRun.appendFileChange(StoredFileChange(path: "\(folders["RUNNEW01"]!)/g.txt", changeType: "Write"))
        context.insert(newRun)
        movedArtifact.path = "\(folders["ARTMOVED"]!)/notes.md"
        context.insert(Artifact(task: task, type: "markdown", path: "\(folders["ARTNEW1"]!)/h.md"))
        context.delete(goneRun)
        context.delete(goneArtifact)

        let onMain = TaskRelatedOutputFolders.legacyOutputFolders(for: task, workspace: workspace)
        // Deleted rows still count until the deletion is saved: the main
        // context keeps them in the task's lists, and the scan always read them.
        let expected = ([ownLegacy] + ["TITLE01", "GOAL002", "INPUT03", "ACCEPT4", "ARTSAVED", "ARTNEW1",
            "ARTMOVED", "RUNSAVED", "RUNEDIT1", "RUNNEW01", "RUNGONE1", "ARTGONE1"].map { folders[$0]! })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        #expect(onMain == expected)

        let probe = OutputFolderProbeFileManager()
        let request = TaskRelatedOutputFoldersReader.request(for: task, workspace: workspace, in: context)
        let offMain = try await self.folders(for: request, in: container, probe: probe)
        #expect(offMain == onMain)
        #expect(probe.probeCount > 0)
        #expect(probe.mainThreadProbeCount == 0)

        // Once saved, the deleted rows leave both answers.
        try context.save()
        let savedOnMain = TaskRelatedOutputFolders.legacyOutputFolders(for: task, workspace: workspace)
        #expect(savedOnMain == expected.filter { $0 != folders["RUNGONE1"]! && $0 != folders["ARTGONE1"]! })
        #expect(try await self.folders(
            for: TaskRelatedOutputFoldersReader.request(for: task, workspace: workspace, in: context),
            in: container) == savedOnMain)

        let roots = WorkspaceFileIndexService.roots(workspace: workspace, task: task)
        #expect(WorkspaceFileIndexService.roots(workspace: workspace, task: task, legacyOutputFolders: savedOnMain) == roots)
        #expect(await WorkspaceFilesReader.taskPlaces(of: task, in: workspace)?.roots
            == WorkspaceFileIndexService.roots(workspace: nil, task: task, legacyOutputFolders: savedOnMain))
        // The task's own legacy folder is its readable task folder, listed once as that.
        #expect(roots.filter { $0.title == "Task Folder" }.map(\.path) == [ownLegacy])
        #expect(roots.filter { $0.title.hasPrefix("Task Output ") }.map(\.path) == savedOnMain.filter { $0 != ownLegacy })
    }

    @Test("A run's raw changes decode off the main actor to the paths of its tool changes")
    func rawChangesDecodeToToolChangePaths() throws {
        let container = try makeContainer()
        defer { withExtendedLifetime(container) {} }
        let context = container.mainContext
        let task = AgentTask(title: "Task", goal: "Goal")
        let run = TaskRun(task: task)
        context.insert(task); context.insert(run)
        run.appendFileChange(StoredFileChange(path: "/w/tool.txt", changeType: "Write"))
        run.appendHostFileChanges([StoredFileChange(path: "/w/seen.txt", changeType: "discovered")])
        #expect(run.allFileChanges.count == 2)
        #expect(TaskRelatedOutputFoldersReader.changePaths(fromJSON: run.fileChangesJSON) == run.fileChanges.map(\.path))
        #expect(TaskRelatedOutputFoldersReader.changePaths(fromJSON: run.fileChangesJSON) == ["/w/tool.txt"])
        #expect(TaskRelatedOutputFoldersReader.changePaths(fromJSON: "not json").isEmpty)
    }

    @Test("A task with no workspace has no folders, and reads nothing")
    func noWorkspaceNoFolders() async throws {
        let root = try temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let mentioned = try folder("NOWSPACE", in: root)
        let container = try makeContainer()
        let context = container.mainContext
        let task = AgentTask(title: "Task", goal: "Use \(mentioned)")
        context.insert(task)
        try context.save()
        let probe = OutputFolderProbeFileManager()
        let request = TaskRelatedOutputFoldersReader.request(for: task, workspace: nil, in: context)
        #expect(try await folders(for: request, in: container, probe: probe).isEmpty)
        #expect(probe.probeCount == 0)
        #expect(TaskRelatedOutputFolders.legacyOutputFolders(for: task, workspace: nil).isEmpty)
    }
}
