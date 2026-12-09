import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

// The capsule's artifact references used to read the task's whole artifact
// list on the main actor; they now read the newest rows a page at a time and
// the kept files' rows by path. These pin that the result is the whole list's,
// over saved and unsaved rows, and that only a few rows are read.
@Suite("Context capsule artifact rows")
@MainActor
struct TaskContextArtifactRowsTests {
    @Test("Thousands of saved rows give the whole list's references from one page and the kept files' rows")
    func thousandsOfSavedRows() throws {
        let fixture = try RowsFixture(folderFiles: 40)
        defer { fixture.remove() }
        // Folder file i is modified at 1,000 + i, the last ten at 3,200 + i,
        // among the newest rows, and registered by a row soon after.
        for index in 0..<40 {
            let modified = index < 30 ? 1_000 + Double(index) : 3_200 + Double(index)
            try fixture.touch(fixture.folderFile(index), at: modified)
            fixture.row(fixture.folderFile(index), at: modified + 0.5)
        }
        // 2,600 files outside both roots, one row each; every fifth gets a
        // second version later, and a few of the newest an extra row long
        // before the rest of their history.
        for index in 0..<2_600 {
            let file = fixture.outsideFile(index)
            fixture.row(file, at: Double(index))
            if index % 5 == 0 { fixture.row(file, at: Double(index) + 700.5, version: 2) }
            if index >= 2_580, index % 3 == 0 { fixture.row(file, at: Double(index - 2_580) + 0.25) }
            if index >= 2_500, index % 2 == 0 { try fixture.create(file) }
        }
        // The newest rows of all: dependency files the capsule never shows.
        for index in 0..<20 { fixture.row(fixture.dependencyFile(index), at: 5_000 + Double(index)) }
        // Runs report two folder files, a kept outside file, one with no row
        // and one that is gone.
        let unrowed = fixture.outsideFile(9_999)
        try fixture.create(unrowed)
        fixture.run(at: 10, reporting: [fixture.folderFile(5), fixture.folderFile(6), fixture.outsideFile(2_598), unrowed])
        fixture.run(at: 20, reporting: [fixture.folderFile(5), fixture.outsideFile(2_597)])
        try fixture.context.save()

        let (paged, rowsRead) = try fixture.pagedReferences()
        let whole = fixture.wholeListReferences()
        #expect(paged == whole)
        #expect(paged.count == 30)
        // The second version and the early row of a kept file are both merged.
        let early = try #require(paged.first { $0.path.hasSuffix("/outside-2595.md") })
        #expect(early.version == 2)
        #expect(early.sourcePointers.filter { $0.kind == "artifact" }.count == 3)
        // Some 3,200 saved rows; one page of 64 and the kept files' own rows.
        #expect(fixture.task.artifacts.count > 3_000)
        #expect(rowsRead < 200)
    }

    @Test("Unsaved rows count as they are now, and reading leaves them unsaved as they are")
    func unsavedRowsCountAsTheyAreNow() throws {
        let fixture = try RowsFixture(folderFiles: 0)
        defer { fixture.remove() }
        for index in 0..<500 {
            try fixture.create(fixture.outsideFile(index))
            fixture.row(fixture.outsideFile(index), at: Double(index))
        }
        try fixture.context.save()

        // A new row, the newest; a saved kept row renamed; an old row moved
        // to the front; a kept row deleted.
        fixture.row(fixture.outsideFile(9_000), at: 10_000)
        let rows = fixture.task.artifacts
        let renamed = try #require(rows.first { $0.path == fixture.outsideFile(499) })
        renamed.path = fixture.outsideFile(9_001)
        let moved = try #require(rows.first { $0.path == fixture.outsideFile(3) })
        moved.createdAt = Date(timeIntervalSince1970: 9_000)
        let deleted = try #require(rows.first { $0.path == fixture.outsideFile(498) })
        fixture.task.artifacts.removeAll { $0 === deleted }
        fixture.context.delete(deleted)

        let (paged, _) = try fixture.pagedReferences()
        #expect(paged == fixture.wholeListReferences())
        let names = paged.map { ($0.path as NSString).lastPathComponent }
        // By newest row: the rename keeps its row's date, the moved row and
        // the new one lead.
        #expect(names.suffix(3) == ["outside-9001.md", "outside-0003.md", "outside-9000.md"])
        #expect(names.first == "outside-0471.md")
        #expect(!names.contains("outside-0499.md"))
        #expect(!names.contains("outside-0498.md"))

        // The read wrote nothing over the unsaved edits.
        #expect(renamed.path == fixture.outsideFile(9_001))
        #expect(moved.createdAt == Date(timeIntervalSince1970: 9_000))
        try fixture.context.save()
        let fresh = ModelContext(fixture.container)
        let stored = try fresh.fetch(FetchDescriptor<Artifact>()).map(\.path)
        #expect(stored.contains(fixture.outsideFile(9_001)))
        #expect(!stored.contains(fixture.outsideFile(499)))
    }

    @Test("Rows of one date across a page's edge rank by key, not by the store's order")
    func equalDatesAcrossAPageEdge() throws {
        let fixture = try RowsFixture(folderFiles: 0)
        defer { fixture.remove() }
        // The store returns rows of one date by version, newest first, so the
        // first page holds the lowest keys; the capsule keeps the highest.
        for index in 0..<100 {
            fixture.row(fixture.outsideFile(index), at: 50, version: 1_000 - index)
        }
        try fixture.context.save()

        let (paged, rowsRead) = try fixture.pagedReferences()
        #expect(paged == fixture.wholeListReferences())
        #expect(paged.map { ($0.path as NSString).lastPathComponent }
            == (70..<100).map { String(format: "outside-%04d.md", $0) })
        // A page of 64 all of that date settles nothing; the next holds all.
        #expect(rowsRead == 64 + 100 + 30)
    }

    @Test("Thirty files a run reported read no page, only their own rows")
    func reportedFilesReadNoPage() throws {
        let fixture = try RowsFixture(folderFiles: 35)
        defer { fixture.remove() }
        for index in 0..<35 {
            try fixture.touch(fixture.folderFile(index), at: 1_000 + Double(index))
            fixture.row(fixture.folderFile(index), at: 1_000.5 + Double(index))
        }
        for index in 0..<1_000 { fixture.row(fixture.outsideFile(index), at: 5_000 + Double(index)) }
        fixture.run(at: 10, reporting: (0..<35).map(fixture.folderFile))
        try fixture.context.save()

        let (paged, rowsRead) = try fixture.pagedReferences()
        #expect(paged == fixture.wholeListReferences())
        #expect(paged.map(\.path) == (5..<35).map { fixture.listedPath(fixture.folderFile($0)) })
        #expect(rowsRead == 30)
    }

    @Test("Rows stored under another spelling of their file are found")
    func rowsUnderAnotherSpellingAreFound() throws {
        // The workspace is opened through a symlink: rows store the task's
        // spelling, the keys the resolved one. Resolving also strips macOS's
        // `/private`, so a row stored with it keys without it.
        let fixture = try RowsFixture(folderFiles: 2, workspaceThroughSymlink: true)
        defer { fixture.remove() }
        let resolved = URL(fileURLWithPath: fixture.folderFile(0)).resolvingSymlinksInPath().path
        #expect(resolved != fixture.folderFile(0))
        try fixture.touch(fixture.folderFile(0), at: 1_000)
        try fixture.touch(fixture.folderFile(1), at: 1_001)
        fixture.row(fixture.folderFile(0), at: 1_500)
        fixture.row(fixture.folderFile(0), at: 1_600, version: 2)
        fixture.row(fixture.folderFile(1), at: 1_700)
        let outside = fixture.outsideFile(1)
        #expect(outside.hasPrefix("/var/"))
        try fixture.create(outside)
        fixture.row(outside, at: 900)
        fixture.row("/private" + outside, at: 950, version: 2)
        // Reported, so it ranks first and no page reads its rows.
        fixture.run(at: 10, reporting: [outside])
        try fixture.context.save()

        let (paged, _) = try fixture.pagedReferences()
        #expect(paged == fixture.wholeListReferences())
        #expect(paged.map(\.version) == [2, 1, 2])
        #expect(paged.map { $0.sourcePointers.filter { $0.kind == "artifact" }.count } == [2, 1, 2])
    }

    @Test("Rows stored with a relative path are found, in any form")
    func relativeStoredPathsAreFound() throws {
        // An imported task keeps the paths its file gave: the folder's files
        // have rows that name them relative, in forms no spelling of a file's
        // key lists. The newest page holds them, but a folder file ranks by
        // its own date, so only the read of the kept files' rows could merge
        // them.
        let fixture = try RowsFixture(folderFiles: 3)
        defer { fixture.remove() }
        for index in 0..<3 { try fixture.touch(fixture.folderFile(index), at: 1_000 + Double(index)) }
        let folder = String(fixture.folder.dropFirst(fixture.root.count + 1))
        fixture.row(folder + "/report-00.md", at: 1_400)
        fixture.row("./" + folder + "/report-00.md", at: 1_500, version: 3)
        fixture.row(folder + "/sub/../report-01.md", at: 1_600, version: 2)
        fixture.row(folder + "//report-02.md", at: 1_700, version: 4)
        for index in 0..<200 {
            try fixture.create(fixture.outsideFile(index))
            fixture.row(fixture.outsideFile(index), at: Double(index))
        }
        try fixture.context.save()

        let (paged, _) = try fixture.pagedReferences()
        #expect(paged == fixture.wholeListReferences())
        #expect(paged.suffix(3).map(\.version) == [3, 2, 4])
        #expect(paged.suffix(3).map { $0.sourcePointers.filter { $0.kind == "artifact" }.count } == [2, 1, 1])
    }

    @Test("A launch's copy of a task keeps the rows copied into it")
    func launchCopyKeepsItsRows() throws {
        // Prompt assembly refreshes the capsule from a copy of the task that
        // no context holds; its rows were copied into it.
        let fixture = try RowsFixture(folderFiles: 2)
        defer { fixture.remove() }
        try fixture.touch(fixture.folderFile(0), at: 1_000)
        try fixture.touch(fixture.folderFile(1), at: 1_001)
        fixture.row(fixture.folderFile(0), at: 1_500)
        fixture.row(fixture.folderFile(0), at: 1_600, version: 2)
        for index in 0..<3 {
            try fixture.create(fixture.outsideFile(index))
            fixture.row(fixture.outsideFile(index), at: 900 + Double(index))
        }
        try fixture.context.save()

        let projection = DetachedLaunchProjection(AgentTaskLaunchSnapshot(task: fixture.task), from: fixture.task)
        let copy = projection.task
        #expect(copy.modelContext == nil)
        let (paged, rowsRead) = try fixture.pagedReferences(of: copy)
        #expect(paged == fixture.wholeListReferences(of: copy))
        #expect(paged == (try fixture.pagedReferences()).0)
        #expect(paged.map(\.version) == [1, 1, 1, 2, 1])
        #expect(paged.map { $0.sourcePointers.filter { $0.kind == "artifact" }.count } == [1, 1, 1, 2, 0])
        #expect(rowsRead == 0)
    }
}

/// A task with a folder of markdown files, a workspace around it, and a
/// folder outside both; rows and runs added per test.
@MainActor
private struct RowsFixture {
    let root: String
    let outside: String
    let folder: String
    let container: ModelContainer
    let context: ModelContext
    let task: AgentTask

    init(folderFiles: Int, workspaceThroughSymlink: Bool = false) throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-capsule-rows-\(UUID().uuidString)").path
        let real = (base as NSString).appendingPathComponent("workspace")
        outside = (base as NSString).appendingPathComponent("outside")
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        if workspaceThroughSymlink {
            root = (base as NSString).appendingPathComponent("workspace-link")
            try FileManager.default.createSymbolicLink(atPath: root, withDestinationPath: real)
        } else {
            root = real
        }
        container = try ModelContainer(for: ASTRASchema.current, migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        zzRetainedContainers.append(container)
        context = ModelContext(container)
        let workspace = Workspace(name: "Capsule Rows", primaryPath: root)
        task = AgentTask(title: "Capsule rows", goal: "Keep the newest references", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        for index in 0..<folderFiles { try create(folderFile(index)) }
    }

    func folderFile(_ index: Int) -> String {
        (folder as NSString).appendingPathComponent(String(format: "report-%02d.md", index))
    }

    func outsideFile(_ index: Int) -> String {
        (outside as NSString).appendingPathComponent(String(format: "outside-%04d.md", index))
    }

    func dependencyFile(_ index: Int) -> String {
        (root as NSString).appendingPathComponent("node_modules/pkg/dep-\(index).js")
    }

    /// The path the folder walk gives a file.
    func listedPath(_ file: String) -> String {
        let name = (file as NSString).lastPathComponent
        return TaskOutputDiscovery.files(in: folder).first { $0.relativePath == name }?.path ?? "missing \(name)"
    }

    func create(_ file: String) throws {
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "# \((file as NSString).lastPathComponent)".write(toFile: file, atomically: true, encoding: .utf8)
    }

    func touch(_ file: String, at seconds: Double) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file)
    }

    func row(_ path: String, at seconds: Double, version: Int = 1) {
        let row = Artifact(task: task, type: "markdown", path: path, version: version)
        row.createdAt = Date(timeIntervalSince1970: seconds)
        context.insert(row)
    }

    func run(at seconds: Double, reporting paths: [String]) {
        let run = TaskRun(task: task)
        run.startedAt = Date(timeIntervalSince1970: seconds)
        run.completedAt = Date(timeIntervalSince1970: seconds + 5)
        run.status = .completed
        for path in paths {
            run.appendFileChange(StoredFileChange(path: path, changeType: "Write", timestamp: run.startedAt))
        }
        context.insert(run)
    }

    /// The references the capsule keeps, and the saved rows it read for them.
    func pagedReferences() throws -> ([TaskContextState.ArtifactReference], Int) {
        try pagedReferences(of: task)
    }

    func pagedReferences(of task: AgentTask) throws -> ([TaskContextState.ArtifactReference], Int) {
        let outputs = TaskOutputPathResolver(task: task, observation: nil)
        let rows = try TaskContextArtifactRows(task: task)
        let references = try TaskContextStateManager.artifactReferences(
            rows: rows,
            recordedChanges: TaskContextStateManager.recordedFileChanges(for: task),
            discoveredFiles: outputs.discoveredFiles,
            outputs: outputs,
            limit: 30
        )
        return (references, rows.savedRowsRead)
    }

    /// The same rule over the task's whole list, as it read before.
    func wholeListReferences() -> [TaskContextState.ArtifactReference] {
        wholeListReferences(of: task)
    }

    func wholeListReferences(of task: AgentTask) -> [TaskContextState.ArtifactReference] {
        WholeListArtifactRule.references(task: task, outputs: TaskOutputPathResolver(task: task, observation: nil))
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent)
    }
}

/// Containers outlive their suite: a model whose container is released
/// traps when a later suite touches it.
@MainActor private var zzRetainedContainers: [ModelContainer] = []

/// The capsule's artifact rule read off the whole list, as it was written
/// before the rows were paged: the oracle the paged read must match.
@MainActor
private enum WholeListArtifactRule {
    static func references(
        task: AgentTask, outputs: TaskOutputPathResolver, limit: Int = 30
    ) -> [TaskContextState.ArtifactReference] {
        let discoveredFiles = outputs.discoveredFiles
        let recordedChanges = TaskContextStateManager.recordedFileChanges(for: task)
        let rows = task.artifacts
            .filter { !$0.isDeleted }
            .sorted { ($0.createdAt, $0.version) < ($1.createdAt, $1.version) }
        func key(_ path: String) -> String {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/") else { return trimmed }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        let rowEntries: [(path: String, key: String?)] = rows.map { row in
            let path = outputs.normalizedPath(row.path)
            guard outputs.isUserFacingNormalized(path) else { return (path, nil) }
            let rowKey = key(path)
            return (path, rowKey.isEmpty ? nil : rowKey)
        }
        let fileKeys: [String?] = discoveredFiles.map { key($0.path).isEmpty ? nil : key($0.path) }
        var newestRow: [String: Date] = [:]
        for case let (row, (_, rowKey?)) in zip(rows, rowEntries) { newestRow[rowKey] = row.createdAt }
        var fileDate: [String: Date] = [:]
        for case let (file, fileKey?) in zip(discoveredFiles, fileKeys) {
            fileDate[fileKey] = max(fileDate[fileKey] ?? .distantPast, file.modifiedAt ?? .distantPast)
        }
        var latestRecord: [String: Int] = [:]
        for (index, record) in recordedChanges.enumerated() {
            let path = outputs.normalizedPath(record.change.path)
            let recordKey = key(path)
            guard !recordKey.isEmpty, fileDate[recordKey] != nil
                || (newestRow[recordKey] != nil && outputs.fileExists(normalizedPath: path)) else { continue }
            latestRecord[recordKey] = index
        }
        let recorded = latestRecord.sorted { $0.value < $1.value }.map(\.key)
        var kept = Array(recorded.suffix(limit))
        if recorded.count < limit {
            let others = Set(newestRow.keys).union(fileDate.keys).subtracting(recorded)
            kept = others
                .map { (date: fileDate[$0] ?? newestRow[$0] ?? .distantPast, key: $0) }
                .sorted { ($0.date, $0.key) < ($1.date, $1.key) }
                .suffix(limit - recorded.count)
                .map(\.key) + recorded
        }
        let keptSet = Set(kept)
        var references: [String: TaskContextState.ArtifactReference] = [:]
        for (row, entry) in zip(rows, rowEntries) {
            guard let rowKey = entry.key, keptSet.contains(rowKey) else { continue }
            let pointer = TaskContextStateManager.sourcePointer(
                kind: "artifact", id: row.id.uuidString, path: entry.path, summary: "Generated artifact")
            let incoming = TaskContextState.ArtifactReference(
                type: ArtifactKind(rawValue: row.type).rawValue, path: entry.path, version: row.version,
                isStale: !outputs.fileExists(normalizedPath: entry.path), sourcePointers: [pointer])
            guard let existing = references[rowKey] else { references[rowKey] = incoming; continue }
            let merged = TaskContextStateManager.dedupeSourcePointers(existing.sourcePointers + [pointer])
            if incoming.version >= existing.version {
                references[rowKey] = TaskContextState.ArtifactReference(
                    type: incoming.type, path: incoming.path, version: incoming.version,
                    isStale: incoming.isStale, sourcePointers: merged)
            } else {
                references[rowKey]?.sourcePointers = merged
            }
        }
        for case let (file, fileKey?) in zip(discoveredFiles, fileKeys) where keptSet.contains(fileKey) {
            let pointer = TaskContextStateManager.sourcePointer(
                kind: "task_output_file", path: file.path, summary: "Discovered task output artifact \(file.relativePath)")
            if let existing = references[fileKey] {
                references[fileKey]?.sourcePointers = TaskContextStateManager.dedupeSourcePointers(
                    existing.sourcePointers + [pointer])
            } else {
                references[fileKey] = TaskContextState.ArtifactReference(
                    type: file.type, path: file.path, version: 1, isStale: false, sourcePointers: [pointer])
            }
        }
        return kept.compactMap { references[$0] }
    }
}
