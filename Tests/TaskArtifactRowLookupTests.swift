import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA
import ASTRACore

/// Recording a file must not cost more as a task grows. A long task in
/// production held 30,323 rows: every tool write filtered all of them for the
/// file's next version, and every run close resolved and stat'd each one,
/// twice, about 9 s on the main actor per pass. These pin the cost in rows
/// read and `fileExists` calls, not seconds, on a task with thousands of rows.
@Suite("Artifact rows are read by path, not through the whole list")
@MainActor
struct TaskArtifactRowLookupTests {
    static let historySize = 5_000

    @Test("A run close reads the rows of its own files and the listed ones, and stats only its own")
    func runCloseReadsOnlyTheRowsItNeeds() throws {
        let fixture = try RowLookupFixture()
        defer { fixture.removeFiles() }
        let dayAgo = Date().addingTimeInterval(-86_400)
        // Forty files from earlier runs are still in the folder and listed;
        // the rest of the history is rows of files that are gone.
        var listed: [TaskOutputDiscoveredFile] = []
        for index in 0..<40 {
            let path = try fixture.write("evidence/capture-\(index).json", modifiedAt: dayAgo)
            listed.append(fixture.listing(path, modifiedAt: dayAgo))
        }
        try fixture.seedHistory(listedPaths: listed.map(\.path), createdAt: dayAgo)
        // Five files reached the folder outside any run and have no row.
        for index in 0..<5 {
            let path = try fixture.write("inbox/arrived-\(index).csv", modifiedAt: dayAgo)
            listed.append(fixture.listing(path, modifiedAt: dayAgo))
        }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-60))
        let report = try fixture.write("report.md", modifiedAt: run.startedAt.addingTimeInterval(30))
        let files = listed + [fixture.listing(report, modifiedAt: run.startedAt.addingTimeInterval(30))]

        let verification = fixture.reconcile(files, run: run)
        #expect(verification.summary.createdArtifacts.map(\.path) == [report])
        #expect(verification.summary.createdArtifacts.map(\.version) == [1])
        #expect(verification.summary.auditFields["unregistered_file_count"] == "5")
        // The listed files' rows, to tell which listed files have one. No
        // row of the run's file existed, and none was dated in its window.
        #expect(verification.rowsRead == 40)
        #expect(verification.existsCalls == 1)
        #expect(verification.summary.currentArtifacts.map(\.path) == [report])
        #expect(verification.summary.staleArtifacts.isEmpty)

        // The settlement's second pass, after a save, as finalization runs it.
        try fixture.context.save()
        let finalization = fixture.reconcile(files, run: run)
        #expect(finalization.summary.createdArtifacts.isEmpty)
        #expect(finalization.summary.auditFields["unregistered_file_count"] == "5")
        // The report's row, once as its file's row and once as the row dated
        // in the window, and the forty listed files' rows.
        #expect(finalization.rowsRead == 42)
        #expect(finalization.existsCalls == 1)
        #expect(fixture.storedRowCount() == Self.historySize + 1)
    }

    @Test("A listed file whose row stores another spelling of its path is not counted as unregistered")
    func listedFileMatchesOtherSpellings() throws {
        let fixture = try RowLookupFixture()
        defer { fixture.removeFiles() }
        let dayAgo = Date().addingTimeInterval(-86_400)
        let relative = try fixture.write("inbox/relative.csv", modifiedAt: dayAgo)
        let toggled = try fixture.write("inbox/toggled.csv", modifiedAt: dayAgo)
        let rowless = try fixture.write("inbox/rowless.csv", modifiedAt: dayAgo)
        // Rows written before paths were normalized: one relative to the
        // workspace, one with macOS's `/private` prefix the other way round.
        let workspace = URL(fileURLWithPath: fixture.root).resolvingSymlinksInPath().standardizedFileURL.path
        try #require(relative.hasPrefix(workspace + "/"))
        let relativeSpelling = String(relative.dropFirst(workspace.count + 1))
        let toggledSpelling = toggled.hasPrefix("/private/") ? String(toggled.dropFirst("/private".count)) : "/private" + toggled
        try fixture.seedHistory(listedPaths: [relativeSpelling, toggledSpelling], createdAt: dayAgo)
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-60))
        let files = [relative, toggled, rowless].map { fixture.listing($0, modifiedAt: dayAgo) }

        let verification = fixture.reconcile(files, run: run)
        #expect(verification.summary.createdArtifacts.isEmpty)
        #expect(verification.summary.auditFields["unregistered_file_count"] == "1")
        #expect(verification.rowsRead == 2)
    }

    @Test("A recorded write reads one row of its path for the next version")
    func recordedWriteReadsOneRow() throws {
        let fixture = try RowLookupFixture()
        defer { fixture.removeFiles() }
        let path = try fixture.write("notes/plan.md", modifiedAt: Date())
        try fixture.seedHistory(listedPaths: [], createdAt: Date().addingTimeInterval(-86_400), versionsOf: path)

        let first = try #require(fixture.persistChange(to: path))
        #expect(first.artifact.version == 4)
        #expect(first.rowsRead == 1)

        // Not saved yet: the row just added is read from the context.
        let second = try #require(fixture.persistChange(to: path))
        #expect(second.artifact.version == 5)
        #expect(second.rowsRead == 2)

        let other = try fixture.write("notes/other.md", modifiedAt: Date())
        let fresh = try #require(fixture.persistChange(to: other))
        #expect(fresh.artifact.version == 1)
        #expect(fresh.rowsRead == 0)

        try fixture.context.save()
        #expect(fixture.storedRowCount() == Self.historySize + 3)
    }

    @Test("An unsaved change to a saved row counts by its current values")
    func unsavedChangeCountsByCurrentValues() throws {
        let fixture = try RowLookupFixture()
        defer { fixture.removeFiles() }
        let path = try fixture.write("notes/plan.md", modifiedAt: Date())
        let moved = try fixture.write("notes/moved.md", modifiedAt: Date())
        try fixture.seedHistory(listedPaths: [], createdAt: Date().addingTimeInterval(-86_400), versionsOf: path)
        let top = try #require(fixture.task.artifacts.first { $0.path == path && $0.version == 3 })
        top.path = moved

        #expect(TaskArtifactRowLookup.highestVersion(storedAt: [path], in: fixture.task) == 2)
        #expect(TaskArtifactRowLookup.highestVersion(storedAt: [moved], in: fixture.task) == 3)
        #expect(TaskArtifactRowLookup.rows(of: fixture.task, storedAt: [path]).map(\.version).sorted() == [1, 2])
        #expect(TaskArtifactRowLookup.storedPaths(of: fixture.task, among: [path, moved]) == [path, moved])
        // Reading saved rows leaves the unsaved change where it was.
        #expect(top.path == moved)
        #expect(fixture.context.changedModelsArray.contains { $0.persistentModelID == top.persistentModelID })

        fixture.context.delete(top)
        #expect(TaskArtifactRowLookup.highestVersion(storedAt: [moved], in: fixture.task) == 0)
    }

    @Test("Unsaved changes to a file's highest saved rows read a few more rows, not its history")
    func unsavedChangesOnTopReadFewRows() throws {
        let fixture = try RowLookupFixture()
        defer { fixture.removeFiles() }
        let path = try fixture.write("notes/plan.md", modifiedAt: Date())
        let moved = try fixture.write("notes/moved.md", modifiedAt: Date())
        try fixture.seedHistory(
            listedPaths: [],
            createdAt: Date().addingTimeInterval(-86_400),
            versionsOf: path,
            versions: 4_000
        )
        let rows = Dictionary(
            fixture.task.artifacts.filter { $0.path == path }.map { ($0.version, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        try #require(rows.count == 4_000)
        let top = try #require(rows[4_000])
        let second = try #require(rows[3_999])
        let third = try #require(rows[3_998])
        top.path = moved
        fixture.context.delete(second)
        third.path = moved

        let reads = TaskArtifactRowLookup.ReadCount()
        let highest = TaskArtifactRowLookup.$readCount.withValue(reads) {
            TaskArtifactRowLookup.highestVersion(storedAt: [path], in: fixture.task)
        }
        #expect(highest == 3_997)
        // The top 1, then 2, then 4 saved rows; the three on top are changed.
        #expect(reads.rows == 7)
        #expect(TaskArtifactRowLookup.highestVersion(storedAt: [moved], in: fixture.task) == 4_000)
    }

    @Test("A task that shares another task's UUID versions its own rows only")
    func sharedUUIDVersionsOwnRowsOnly() throws {
        let fixture = try RowLookupFixture()
        defer { fixture.removeFiles() }
        let path = try fixture.write("notes/plan.md", modifiedAt: Date())
        try fixture.seedHistory(listedPaths: [], createdAt: Date().addingTimeInterval(-86_400), versionsOf: path)
        let copy = AgentTask(title: "Imported copy", goal: "Create a report artifact", workspace: fixture.task.workspace)
        copy.id = fixture.task.id
        fixture.context.insert(copy)
        try fixture.context.save()

        #expect(TaskArtifactRowLookup.highestVersion(storedAt: [path], in: copy) == 0)
        #expect(TaskArtifactRowLookup.rows(of: copy, storedAt: [path]).isEmpty)
        #expect(TaskArtifactRowLookup.highestVersion(storedAt: [path], in: fixture.task) == 3)
    }

    @Test("One list of a file's stored spellings covers the recorder's and the capsule's cases")
    func storedSpellingsCoverBothReaders() throws {
        // A workspace opened through a symlink, with the task folder inside it.
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-stored-spellings-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        let real = (base as NSString).appendingPathComponent("workspace")
        let link = (base as NSString).appendingPathComponent("workspace-link")
        try FileManager.default.createDirectory(atPath: real + "/tasks/T1", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        let taskFolder = link + "/tasks/T1"
        let scope = TaskOutputVisibilityScope(taskFolder: taskFolder, workspacePath: link)
        let resolvedFolder = scope.taskFolder.resolved
        try #require(resolvedFolder != taskFolder)
        let path = resolvedFolder + "/out/report.md"
        let toggled = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : "/private" + path

        let spellings = TaskArtifactRowLookup.StoredSpellings(taskFolder: taskFolder, workspacePath: link, scope: scope)
        // The capsule's: the roots as the task names them, relative to the
        // workspace, and the `/private` form.
        #expect(spellings.of(path).isSuperset(of: [path, taskFolder + "/out/report.md", "tasks/T1/out/report.md", toggled]))
        // The recorder's: the listing's spelling, and the `/private` form
        // either way for a file outside both roots.
        #expect(spellings.of(path, listedAs: "/listed/report.md").contains("/listed/report.md"))
        #expect(spellings.of("/private/tmp/outside.md").contains("/tmp/outside.md"))
        #expect(spellings.of("/tmp/outside.md").contains("/private/tmp/outside.md"))
        // Without a workspace, relative paths resolve against the task
        // folder's parent.
        let folderOnly = TaskArtifactRowLookup.StoredSpellings(
            taskFolder: taskFolder,
            workspacePath: "",
            scope: TaskOutputVisibilityScope(taskFolder: taskFolder, workspacePath: "")
        )
        #expect(folderOnly.of(path).isSuperset(of: [taskFolder + "/out/report.md", "T1/out/report.md"]))
    }
}

@MainActor
private struct RowLookupFixture {
    let root: String
    let container: ModelContainer
    let context: ModelContext
    let task: AgentTask
    let taskFolder: String

    init() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("astra-artifact-row-lookup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = url.path
        container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Artifact row lookup", primaryPath: root)
        task = AgentTask(title: "Write Report", goal: "Create a report artifact", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        taskFolder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
    }

    /// Saves `TaskArtifactRowLookupTests.historySize` rows: one per listed
    /// path, `versions` versions of `versionsOf`, and rows of files that are
    /// gone.
    func seedHistory(
        listedPaths: [String],
        createdAt: Date,
        versionsOf versioned: String? = nil,
        versions: Int = 3
    ) throws {
        var rows: [Artifact] = []
        for path in listedPaths {
            rows.append(Artifact(task: nil, type: "json", path: path))
        }
        if let versioned {
            for version in 1...versions {
                rows.append(Artifact(task: nil, type: "markdown", path: versioned, version: version))
            }
        }
        let gone = (taskFolder as NSString).appendingPathComponent("history")
        while rows.count < TaskArtifactRowLookupTests.historySize {
            rows.append(Artifact(task: nil, type: "md", path: (gone as NSString).appendingPathComponent("gone-\(rows.count).md")))
        }
        for row in rows {
            row.createdAt = createdAt
            context.insert(row)
        }
        task.artifacts = rows
        try context.save()
    }

    func makeRun(startedAt: Date) -> TaskRun {
        let run = TaskRun(task: task)
        run.startedAt = startedAt
        run.completedAt = startedAt.addingTimeInterval(55)
        run.status = .completed
        run.stopReason = "completed"
        context.insert(run)
        return run
    }

    /// Writes a file in the task folder and returns the path discovery lists
    /// it under, which has symlinks resolved.
    func write(_ relativePath: String, modifiedAt: Date) throws -> String {
        let path = (taskFolder as NSString).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "# \(relativePath)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: path)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func listing(_ path: String, modifiedAt: Date) -> TaskOutputDiscoveredFile {
        TaskOutputDiscoveredFile(
            path: path,
            relativePath: String(path.dropFirst(taskFolder.count + 1)),
            type: URL(fileURLWithPath: path).pathExtension,
            modifiedAt: modifiedAt
        )
    }

    func reconcile(
        _ files: [TaskOutputDiscoveredFile],
        run: TaskRun
    ) -> (summary: TaskArtifactReconciliationSummary, rowsRead: Int, existsCalls: Int) {
        let reads = TaskArtifactRowLookup.ReadCount()
        let fileManager = ExistsCountingFileManager()
        let summary = TaskArtifactRowLookup.$readCount.withValue(reads) {
            TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
                files,
                for: task,
                registering: .writtenBy(run, workspacePath: nil),
                modelContext: context,
                fileManager: fileManager
            )
        }
        return (summary, reads.rows, fileManager.existsCalls)
    }

    func persistChange(to path: String) -> (artifact: Artifact, rowsRead: Int)? {
        let reads = TaskArtifactRowLookup.ReadCount()
        let change = StoredFileChange(from: FileChange(
            path: path,
            changeType: .write,
            content: "# Plan",
            oldString: nil,
            newString: nil,
            timestamp: Date()
        ))
        let artifact = TaskArtifactRowLookup.$readCount.withValue(reads) {
            TaskArtifactPersistenceService.persistFileChangeArtifact(change, for: task, modelContext: context)
        }
        return artifact.map { ($0, reads.rows) }
    }

    func storedRowCount() -> Int {
        (try? context.fetchCount(FetchDescriptor<Artifact>())) ?? -1
    }

    func removeFiles() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

private final class ExistsCountingFileManager: FileManager {
    private(set) var existsCalls = 0

    override func fileExists(atPath path: String) -> Bool {
        existsCalls += 1
        return super.fileExists(atPath: path)
    }
}
