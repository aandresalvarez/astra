import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("A worker handoff lists the task's newest files")
@MainActor
struct TaskRecentArtifactPathsTests {
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let root: String
        let task: AgentTask
        let run: TaskRun

        func path(_ name: String) -> String { (root as NSString).appendingPathComponent(name) }

        func row(_ name: String, second: Double, version: Int = 1) -> Artifact {
            let artifact = Artifact(task: task, type: "txt", path: path(name), version: version)
            artifact.createdAt = TaskRecentArtifactPathsTests.base.addingTimeInterval(second)
            return artifact
        }

        func file(_ name: String, second: Double?) -> TaskOutputDiscoveredFile {
            TaskOutputDiscoveredFile(path: path(name), relativePath: name, type: "txt",
                modifiedAt: second.map { TaskRecentArtifactPathsTests.base.addingTimeInterval($0) })
        }

        func handoffArtifacts(files: [TaskOutputDiscoveredFile] = []) throws -> [String] {
            let event = try #require(TaskWorkerHandoffService.recordCreatedIfNeeded(
                task: task, run: run, modelContext: context, discoveredFiles: files))
            return try #require(TaskWorkerHandoffService.decode(event.payload)).artifactsCreated
        }

        func newestRows(firstPage: Int = 64) throws -> TaskRecentArtifactPaths.Rows {
            try TaskRecentArtifactPaths.newestRows(ownedBy: task.persistentModelID, in: context, firstPage: firstPage)
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-recent-artifacts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let workspace = Workspace(name: "Recent artifacts", primaryPath: root.path)
        let task = AgentTask(title: "Long task", goal: "Write many files", workspace: workspace)
        let run = TaskRun(task: task)
        run.status = .completed
        context.insert(workspace); context.insert(task); context.insert(run)
        return Fixture(container: container, context: context, root: root.path, task: task, run: run)
    }

    @Test("The handoff lists the newest rows first, not the first rows the task made")
    func newestRowsFirst() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        fixture.task.artifacts = (0..<100).map { fixture.row("file-\($0).txt", second: Double($0)) }
        try fixture.context.save()

        let listed = try fixture.handoffArtifacts()
        #expect(listed == (70..<100).reversed().map { fixture.path("file-\($0).txt") })
    }

    @Test("Rows and files are merged by date, each path once at its newest date, undated files last")
    func mergedByDateAndDeduplicated() {
        let rows = [
            TaskRecentArtifactPaths.DatedPath(path: "/w/a.md", date: Self.base.addingTimeInterval(50)),
            TaskRecentArtifactPaths.DatedPath(path: "/w/b.md", date: Self.base.addingTimeInterval(40)),
            TaskRecentArtifactPaths.DatedPath(path: "", date: Self.base.addingTimeInterval(90))
        ]
        let files = [
            TaskOutputDiscoveredFile(path: "/w/z.md", relativePath: "z.md", type: "markdown", modifiedAt: nil),
            TaskOutputDiscoveredFile(path: "/w/a.md", relativePath: "a.md", type: "markdown",
                modifiedAt: Self.base.addingTimeInterval(10)),
            TaskOutputDiscoveredFile(path: "/w/b.md", relativePath: "b.md", type: "markdown",
                modifiedAt: Self.base.addingTimeInterval(60)),
            TaskOutputDiscoveredFile(path: "/w/c.md", relativePath: "c.md", type: "markdown",
                modifiedAt: Self.base.addingTimeInterval(45)),
            TaskOutputDiscoveredFile(path: "/w/y.md", relativePath: "y.md", type: "markdown", modifiedAt: nil),
            TaskOutputDiscoveredFile(path: "/w/y.md", relativePath: "y.md", type: "markdown", modifiedAt: nil)
        ]
        #expect(TaskRecentArtifactPaths.newestFirst(rows: rows, files: files)
            == ["/w/b.md", "/w/a.md", "/w/c.md", "/w/y.md", "/w/z.md"])
        #expect(TaskRecentArtifactPaths.newestFirst(rows: rows, files: files, limit: 2) == ["/w/b.md", "/w/a.md"])
        #expect(TaskRecentArtifactPaths.newestFirst(rows: rows, files: files, limit: 0).isEmpty)
    }

    @Test("Several versions of one file are listed once")
    func versionsListedOnce() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        fixture.task.artifacts = (1...5).map { fixture.row("report.md", second: Double(100 + $0), version: $0) }
            + [fixture.row("notes.md", second: 50)]
        try fixture.context.save()

        #expect(try fixture.handoffArtifacts() == [fixture.path("report.md"), fixture.path("notes.md")])
    }

    @Test("At most 30 paths, rows and files interleaved by date")
    func limitedToThirty() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        // Rows on even seconds, files on odd ones: 40 candidates, one of
        // them named by both a row and a newer file.
        fixture.task.artifacts = (0..<20).map { fixture.row("row-\($0).txt", second: Double(2 * $0)) }
        try fixture.context.save()
        let files = (0..<20).map { fixture.file("file-\($0).txt", second: Double(2 * $0 + 1)) }
            + [fixture.file("row-3.txt", second: 100)]

        let listed = try fixture.handoffArtifacts(files: files)
        let expected = [fixture.path("row-3.txt")] + (0..<40).reversed().compactMap { second -> String? in
            if second.isMultiple(of: 2) { return second == 6 ? nil : fixture.path("row-\(second / 2).txt") }
            return fixture.path("file-\(second / 2).txt")
        }
        #expect(listed.count == TaskRecentArtifactPaths.handoffLimit)
        #expect(listed == Array(expected.prefix(30)))
    }

    @Test("A task with thousands of rows reads one page of them, unsaved changes included")
    func thousandsOfRowsReadOnePage() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let rows = (0..<5_000).map { fixture.row("file-\($0).txt", second: Double($0)) }
        fixture.task.artifacts = rows
        try fixture.context.save()
        // Unsaved: two new rows, one saved row moved to another path and one
        // deleted. The context's values count, not the stored ones.
        fixture.context.insert(fixture.row("new-a.txt", second: 6_000))
        fixture.context.insert(fixture.row("new-b.txt", second: 6_001))
        rows[4_999].path = fixture.path("renamed.txt")
        fixture.context.delete(rows[4_998])

        let read = try fixture.newestRows()
        let expected = [fixture.path("new-b.txt"), fixture.path("new-a.txt"), fixture.path("renamed.txt")]
            + (4_970..<4_998).reversed().map { fixture.path("file-\($0).txt") }
        #expect(read.newest.map(\.path) == Array(expected.prefix(30)))
        #expect(read.fetchedCount == 64)
        // Reading the store leaves the context's unsaved values as they were.
        #expect(rows[4_999].path == fixture.path("renamed.txt"))
        #expect(try fixture.handoffArtifacts() == Array(expected.prefix(30)))
        #expect(rows[4_999].path == fixture.path("renamed.txt"))
    }

    @Test("Rows that repeat one path are read until they name 30 different paths")
    func repeatedPathReadsFurtherPages() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        fixture.task.artifacts = (0..<40).map { fixture.row("file-\($0).txt", second: Double($0)) }
            + (1...200).map { fixture.row("log.txt", second: Double(1_000 + $0), version: $0) }
        try fixture.context.save()

        let read = try fixture.newestRows(firstPage: 32)
        #expect(read.newest.map(\.path)
            == [fixture.path("log.txt")] + (11..<40).reversed().map { fixture.path("file-\($0).txt") })
        // 32 rows of the log, then a page of 256 that holds all 240.
        #expect(read.fetchedCount == 32 + 240)
    }

    @Test("Rows dated the same as a page's last row are all read before the list is cut")
    func equalDatesAcrossAPageBoundary() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        // The store puts the 64 version-2 rows first; by path, a.md comes
        // before every one of them. Imported rows carry whole-second dates,
        // so a tie this size is possible.
        fixture.task.artifacts = (0..<64).map { fixture.row(String(format: "z-%02d.md", $0), second: 500, version: 2) }
            + [fixture.row("a.md", second: 500, version: 1)]
            + (0..<10).map { fixture.row("old-\($0).md", second: Double($0)) }
        try fixture.context.save()

        let read = try fixture.newestRows(firstPage: 64)
        #expect(read.newest.map(\.path)
            == [fixture.path("a.md")] + (0..<29).map { fixture.path(String(format: "z-%02d.md", $0)) })
        // 64 rows that all share the last date, then a page of 512 that holds all 75.
        #expect(read.fetchedCount == 64 + 75)
    }

    @Test("A task with no rows lists its newest files")
    func noRowsListsFiles() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        try fixture.context.save()
        let files = (0..<40).map { fixture.file("out-\($0).csv", second: Double($0)) }

        #expect(try fixture.newestRows().newest.isEmpty)
        #expect(try fixture.handoffArtifacts(files: files) == (10..<40).reversed().map { fixture.path("out-\($0).csv") })
    }
}
