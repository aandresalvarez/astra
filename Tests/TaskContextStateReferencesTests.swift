import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

// The context state keeps a task's 30 newest artifact references and last 50
// changed files. It used to build and merge an entry for every artifact and
// folder file first, 45,000 on one task, and keep 30; it now builds only the
// entries that survive. These pin which ones survive and what they hold.
@Suite("Context state references")
@MainActor
struct TaskContextStateReferencesTests {
    @Test("Rows of files outside the folder rank by their newest row, with every merge into them")
    func newestArtifactKeysSurviveWithTheirMerges() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-context-references-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let workspace = Workspace(name: "Many Artifacts", primaryPath: root)
        let task = AgentTask(title: "Many artifacts", goal: "Keep the newest references", workspace: workspace)
        context.insert(workspace)
        context.insert(task)

        func path(_ index: Int) -> String {
            (root as NSString).appendingPathComponent(String(format: "page-%02d.html", index))
        }
        var clock = 0.0
        func artifact(_ index: Int, version: Int) {
            clock += 1
            let row = Artifact(task: task, type: "html", path: path(index), version: version)
            row.createdAt = Date(timeIntervalSince1970: clock)
            context.insert(row)
        }
        for index in 0..<40 {
            try "<html>\(index)</html>".write(toFile: path(index), atomically: true, encoding: .utf8)
            artifact(index, version: 1)
        }
        // A later version of a key whose first row is too old to be kept, and
        // of one that is kept: both rank by their newer row, merged. Under
        // first-appearance order the first one fell out.
        artifact(5, version: 2)
        artifact(35, version: 2)

        TaskContextStateManager.refresh(task: task)
        let state = try #require(TaskContextStateManager.load(taskFolder: TaskWorkspaceAccess(task: task).taskFolder))
        let artifacts = state.artifacts.filter { $0.path.hasPrefix(root) || $0.path.contains("page-") }
        let expected = (11..<40).filter { $0 != 35 } + [5, 35]
        #expect(artifacts.map(\.path) == expected.map(path))
        for index in [5, 35] {
            let merged = try #require(artifacts.first { $0.path == path(index) })
            #expect(merged.version == 2)
            #expect(merged.sourcePointers.filter { $0.kind == "artifact" }.count == 2)
        }
        #expect(artifacts.allSatisfy { !$0.isStale })
    }

    @Test("Files a run reported outrank every other file, by the latest run that reported them")
    func filesARunReportedRankFirst() throws {
        let fixture = try FolderFixture(fileCount: 6)
        defer { fixture.remove() }
        // Rows for every file, newest for the files no run reported.
        for index in 0..<6 { fixture.row(index, createdAt: 100 + Double(index)) }
        // Run A reports files 3 and 1; run B, later, reports file 3 again.
        fixture.run(startedAt: 10, reporting: [3, 1])
        fixture.run(startedAt: 20, reporting: [3])

        let state = try fixture.refreshedState()
        // Folder files no run reported, by modification date (file i is
        // modified at 1,000 + i), then 1 (run A) and 3 (run B, its latest).
        #expect(state.artifacts.map(\.path) == [0, 2, 4, 5, 1, 3].map(fixture.path))
    }

    @Test("A file a run reported that is gone ranks with the rest, by its row")
    func aReportedFileThatIsGoneRanksByItsRow() throws {
        let fixture = try FolderFixture(fileCount: 4)
        defer { fixture.remove() }
        for index in 0..<4 { fixture.row(index, createdAt: 100 + Double(index)) }
        fixture.run(startedAt: 10, reporting: [1, 3])
        try fixture.deleteFile(3)

        let state = try fixture.refreshedState()
        // File 3 ranks by its row (103 s), older than every listed file's
        // modification date, instead of leading as the latest report.
        #expect(state.artifacts.count == 4)
        let gone = try #require(state.artifacts.first)
        #expect((gone.path as NSString).lastPathComponent == FolderFixture.name(3))
        #expect(gone.isStale)
        #expect(state.artifacts.dropFirst().map(\.path) == [0, 2, 1].map(fixture.path))
    }

    @Test("A folder file's place rests on the file, not on its row")
    func removingARowOfAListedFileLeavesTheReferencesUnchanged() throws {
        // More files than the capsule keeps, each with a row; a run reported
        // the newest three. Rows of the oldest files, which no run reported,
        // are what a retirement of late or swept rows removes. Before, such a
        // file moved behind every row and displaced what the runs made.
        let fixture = try FolderFixture(fileCount: 40)
        defer { fixture.remove() }
        for index in 0..<40 { fixture.row(index, createdAt: 100 + Double(index)) }
        fixture.run(startedAt: 10, reporting: [37, 38, 39])

        let before = try fixture.refreshedState().artifacts
        #expect(before.count == 30)
        #expect(Array(before.suffix(3).map(\.path)) == [37, 38, 39].map(fixture.path))
        #expect(before.map(\.path) == (10..<40).map(fixture.path))

        fixture.deleteRows(of: Array(0..<10))
        let after = try fixture.refreshedState().artifacts
        #expect(after == before)
    }
}

/// A task whose folder holds `fileCount` markdown files, file `i` modified at
/// 1,000 + i seconds, with rows and runs added per test.
@MainActor
private struct FolderFixture {
    let root: String
    let folder: String
    let context: ModelContext
    let task: AgentTask
    let container: ModelContainer

    init(fileCount: Int) throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-context-references-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        context = ModelContext(container)
        let workspace = Workspace(name: "Ranked Artifacts", primaryPath: root)
        task = AgentTask(title: "Ranked artifacts", goal: "Keep what the runs made", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        for index in 0..<fileCount {
            let file = (folder as NSString).appendingPathComponent(Self.name(index))
            try "# \(index)".write(toFile: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000 + Double(index))], ofItemAtPath: file)
        }
    }

    static func name(_ index: Int) -> String { String(format: "report-%02d.md", index) }

    /// The path the capsule reports, as the folder walk spells it.
    func path(_ index: Int) -> String {
        TaskOutputDiscovery.files(in: folder).first { $0.relativePath == Self.name(index) }?.path ?? "missing \(index)"
    }

    func row(_ index: Int, createdAt: Double) {
        let row = Artifact(task: task, type: "markdown", path: (folder as NSString).appendingPathComponent(Self.name(index)))
        row.createdAt = Date(timeIntervalSince1970: createdAt)
        context.insert(row)
    }

    func run(startedAt: Double, reporting indices: [Int]) {
        let run = TaskRun(task: task)
        run.startedAt = Date(timeIntervalSince1970: startedAt)
        run.completedAt = Date(timeIntervalSince1970: startedAt + 5)
        run.status = .completed
        for index in indices {
            run.appendFileChange(StoredFileChange(
                path: (folder as NSString).appendingPathComponent(Self.name(index)),
                changeType: "Write",
                timestamp: run.startedAt
            ))
        }
        context.insert(run)
    }

    func deleteFile(_ index: Int) throws {
        try FileManager.default.removeItem(atPath: (folder as NSString).appendingPathComponent(Self.name(index)))
    }

    func deleteRows(of indices: [Int]) {
        let names = Set(indices.map(Self.name))
        let removed = task.artifacts.filter { names.contains(($0.path as NSString).lastPathComponent) }
        task.artifacts = task.artifacts.filter { !names.contains(($0.path as NSString).lastPathComponent) }
        for row in removed { context.delete(row) }
    }

    func refreshedState() throws -> TaskContextState {
        TaskContextStateManager.refresh(task: task)
        return try #require(TaskContextStateManager.load(taskFolder: folder))
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }
}
