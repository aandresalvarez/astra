import Foundation
import SwiftData
import Testing
import ASTRAModels
@testable import ASTRAPersistence
@testable import ASTRA

/// Startup maintenance retires rows a folder scan added late or in bulk for
/// files the task folder still lists, and nothing else.
@Suite("Folder sweep artifact rows are retired at startup")
@MainActor
struct FolderSweepArtifactRetirementTests {
    private typealias Rule = FolderSweepArtifactRetirement

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    private static func row(_ key: String, at seconds: Double) -> Rule.Row {
        Rule.Row(key: key, createdAt: date(seconds))
    }

    /// A file the walk lists, made long before any run in these tests.
    private static let oldFile = Rule.File(createdAt: date(1), modifiedAt: date(2))

    // MARK: - The rule

    @Test("A row the ledger shows under no turn is retired; one it shows is kept")
    func lateRowsAreRetired() {
        let runs = [
            Rule.Run(startedAt: Self.date(100), completedAt: Self.date(200)),
            Rule.Run(startedAt: Self.date(1_000), completedAt: nil)
        ]
        let rows = [
            Self.row("/f/before-any-run.md", at: 50),
            Self.row("/f/in-run.md", at: 150),
            Self.row("/f/in-grace.md", at: 210),
            Self.row("/f/after-grace.md", at: 211),
            Self.row("/f/unfinished-run.md", at: 1_500)
        ]
        let selection = Rule.select(rows: rows, runs: runs, keptKeys: [], file: { _ in Self.oldFile })
        #expect(selection.retired == [0, 3])
        #expect(selection.late == 2)
    }

    @Test("A file keeps every row unless all of them are retirable")
    func aFileIsRetiredWhole() {
        let runs = [Rule.Run(startedAt: Self.date(100), completedAt: Self.date(200))]
        let rows = [
            Self.row("/f/both-late.md", at: 300),
            Self.row("/f/both-late.md", at: 400),
            // Its first row shows in the run; retiring the late one alone
            // would leave the ledger unchanged, but the file stays whole.
            Self.row("/f/mixed.md", at: 150),
            Self.row("/f/mixed.md", at: 300),
            Self.row("/f/recorded.md", at: 300),
            Self.row("/f/not-listed.md", at: 300)
        ]
        let selection = Rule.select(
            rows: rows, runs: runs, keptKeys: ["/f/recorded.md"],
            file: { $0 == "/f/not-listed.md" ? nil : Self.oldFile }
        )
        #expect(selection.retired == [0, 1])
        #expect(selection.late == 2)
    }

    @Test("A run's sweep is retired only past the per-run limit, and only for files the run did not write")
    func sweepsPastTheLimitAreRetired() {
        let limit = TaskArtifactRegistration.perRunLimit
        let runs = [
            Rule.Run(startedAt: Self.date(100), completedAt: Self.date(200)),
            Rule.Run(startedAt: Self.date(300), completedAt: Self.date(400))
        ]
        // Run 0: one row more than the limit for files it did not write,
        // plus one for a file it modified. Run 1: exactly the limit.
        var rows = (0...limit).map { Self.row("/f/swept-\($0).md", at: 199) }
        rows.append(Self.row("/f/written.md", at: 199))
        rows += (0..<limit).map { Self.row("/f/under-\($0).md", at: 399) }
        let written = Rule.File(createdAt: Self.date(1), modifiedAt: Self.date(150))
        let selection = Rule.select(rows: rows, runs: runs, keptKeys: [], file: {
            $0 == "/f/written.md" ? written : Self.oldFile
        })
        #expect(selection.retired == Array(0...limit))
        #expect(selection.late == 0)
    }

    @Test("A file changed since its first row keeps its rows, and still counts toward its run's sweep")
    func aChangedFileKeepsItsRows() {
        let limit = TaskArtifactRegistration.perRunLimit
        let runs = [Rule.Run(startedAt: Self.date(100), completedAt: Self.date(200))]
        // Late rows for a file unchanged since, one changed after its row,
        // and one whose date does not read.
        var rows = [
            Self.row("/f/late-unchanged.md", at: 300),
            Self.row("/f/late-changed.md", at: 300),
            Self.row("/f/late-undated.md", at: 300)
        ]
        // A sweep one past the limit, one of whose files changed after it.
        rows += (0...limit).map { Self.row("/f/swept-\($0).md", at: 199) }
        let changedAfter = Rule.File(createdAt: Self.date(1), modifiedAt: Self.date(500))
        let selection = Rule.select(rows: rows, runs: runs, keptKeys: [], file: { key in
            switch key {
            case "/f/late-changed.md", "/f/swept-0.md": return changedAfter
            case "/f/late-undated.md": return Rule.File(createdAt: Self.date(1), modifiedAt: nil)
            default: return Self.oldFile
            }
        })
        #expect(selection.retired == [0] + Array(4...(limit + 3)))
        #expect(selection.late == 1)
    }

    @Test("A file whose dates do not read may be the run's own: it neither counts toward a sweep nor goes with one")
    func undatedFilesAreNotSwept() {
        let limit = TaskArtifactRegistration.perRunLimit
        let runs = [
            Rule.Run(startedAt: Self.date(100), completedAt: Self.date(200)),
            Rule.Run(startedAt: Self.date(300), completedAt: Self.date(400))
        ]
        // Run 0: a sweep past the limit even without its file of unknown
        // birth. Run 1: past the limit only if its two undated files count.
        var rows = (0...(limit + 1)).map { Self.row("/f/a-\($0).md", at: 199) }
        rows += (0...limit).map { Self.row("/f/b-\($0).md", at: 399) }
        let unborn = Rule.File(createdAt: nil, modifiedAt: Self.date(2))
        let unmodified = Rule.File(createdAt: Self.date(1), modifiedAt: nil)
        let selection = Rule.select(rows: rows, runs: runs, keptKeys: [], file: { key in
            switch key {
            case "/f/a-0.md", "/f/b-0.md": return unborn
            case "/f/b-1.md": return unmodified
            default: return Self.oldFile
            }
        })
        #expect(selection.retired == Array(1...(limit + 1)))
        #expect(selection.late == 0)
    }

    @Test("A relative path names a file from any folder above it")
    func relativeTails() {
        #expect(Rule.relativeTail("./a/../b/c.md") == "b/c.md")
        #expect(Rule.relativeTail(" a\\b.md ") == "a/b.md")
        #expect(Rule.relativeTail("/a/b.md") == nil)
        #expect(Rule.relativeTail("./") == nil)
        #expect(Rule.tails(of: "/a/b/c.md") == ["c.md", "b/c.md", "a/b/c.md"])
    }

    @Test("Files are read only for rows every other check left in")
    func filesAreReadOnlyForCandidates() {
        let runs = [Rule.Run(startedAt: Self.date(100), completedAt: Self.date(200))]
        let rows = [
            Self.row("/f/late.md", at: 300),
            Self.row("/f/in-run.md", at: 150),
            Self.row("/f/recorded.md", at: 300)
        ]
        var asked: [String] = []
        _ = Rule.select(rows: rows, runs: runs, keptKeys: ["/f/recorded.md"], file: { key in
            asked.append(key)
            return Self.oldFile
        })
        #expect(asked == ["/f/late.md"])
    }

    @Test("A row is keyed by its path in the task folder, under either spelling of the folder")
    func folderKeys() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-sweep-keys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real/task").path
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link").path,
            withDestinationPath: root.appendingPathComponent("real").path)
        let folder = Rule.Folder(taskFolder: root.appendingPathComponent("link/task").path)
        let linked = root.appendingPathComponent("link/task").standardizedFileURL.path
        let resolved = URL(fileURLWithPath: real).resolvingSymlinksInPath().path
        #expect(folder.key(linked + "/a/report.md") == linked + "/a/report.md")
        #expect(folder.key(resolved + "/a/report.md") == linked + "/a/report.md")
        #expect(folder.key(linked + "/a/../report.md") == linked + "/report.md")
        #expect(folder.key(linked + "-other/report.md") == nil)
        #expect(folder.key("report.md") == nil)
    }

    // MARK: - The store

    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let root: URL
        let task: AgentTask
        let taskFolder: String
        let retired: [String]
        let kept: [String]
    }

    /// Never release a container a test fetched through.
    private static var retainedContainers: [ModelContainer] = []

    private func makeFixture() throws -> Fixture {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        Self.retainedContainers.append(container)
        let context = ModelContext(container)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-sweep-rows-\(UUID().uuidString)", isDirectory: true)
        let workspace = Workspace(name: "Sweep rows", primaryPath: root.path)
        let task = AgentTask(title: "Analysis", goal: "Write the report", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        let taskFolder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()

        let run = TaskRun(task: task)
        run.startedAt = Self.date(1_000)
        run.completedAt = Self.date(2_000)
        run.status = .completed
        run.appendFileChange(StoredFileChange(
            path: taskFolder + "/recorded.md", changeType: "Write", timestamp: run.startedAt))
        context.insert(run)

        func file(_ name: String, modifiedAt: Double = 10) throws -> String {
            let path = taskFolder + "/" + name
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try "# \(name)".write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([
                .creationDate: Self.date(modifiedAt), .modificationDate: Self.date(modifiedAt)
            ], ofItemAtPath: path)
            return path
        }
        func row(_ path: String, at seconds: Double, version: Int = 1, content: String? = nil) {
            let artifact = Artifact(task: task, type: "markdown", path: path, content: content)
            artifact.version = version
            artifact.createdAt = Self.date(seconds)
            context.insert(artifact)
        }

        // Late: after the run's grace, or before any run.
        let late = try file("data/late.md")
        let early = try file("early.md")
        row(late, at: 2_100)
        row(early, at: 500)
        // Kept: shown under the run, recorded by it, gone, outside the folder,
        // with saved text, or a later version.
        let shown = try file("shown.md")
        row(shown, at: 1_500)
        let recorded = try file("recorded.md")
        row(recorded, at: 2_100)
        let gone = taskFolder + "/gone.md"
        row(gone, at: 2_100)
        let outside = root.path + "/elsewhere/notes.md"
        row(outside, at: 2_100)
        let snapshot = try file("snapshot.md")
        row(snapshot, at: 2_100, content: "# Saved")
        // Changed after its row: a fork from a checkpoint in between lists
        // it only by the row.
        let changed = try file("changed.md", modifiedAt: 2_500)
        row(changed, at: 2_100)
        let versioned = try file("versioned.md")
        row(versioned, at: 2_100)
        row(versioned, at: 2_200, version: 2)
        try context.save()
        // `versioned` stays last: the tests count its two rows by it.
        return Fixture(
            container: container, context: context, root: root, task: task, taskFolder: taskFolder,
            retired: [late, early], kept: [shown, recorded, gone, outside, snapshot, changed, versioned]
        )
    }

    private func paths(of task: AgentTask, in context: ModelContext) throws -> [String] {
        let owner = task.persistentModelID
        let rows = try context.fetch(FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
            for: owner, in: context,
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
            portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner })))
        return rows.map(\.path).sorted()
    }

    private func retirementEvents(of task: AgentTask, in context: ModelContext) throws -> [TaskEvent] {
        let taskID = task.id
        let info = TaskEventTypes.System.info.rawValue
        return try context.fetch(FetchDescriptor<TaskEvent>()).filter {
            $0.task?.id == taskID && $0.type == info && $0.payload.contains("folder scan")
        }
    }

    @Test("A dry run counts the retirable rows and deletes nothing")
    func dryRunCountsWithoutDeleting() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let report = FolderSweepArtifactRetirement.retire(modelContext: fixture.context, dryRun: true)

        #expect(report.failure == nil)
        #expect(report.lateRows == 2)
        #expect(report.sweptRows == 0)
        #expect(report.taskCount == 1)
        #expect(report.retiredRows == 0)
        #expect(!fixture.context.hasChanges)
        let all = (fixture.retired + fixture.kept + [fixture.kept.last!]).sorted()
        #expect(try paths(of: fixture.task, in: fixture.context) == all)
    }

    @Test("Retiring deletes only the rule's rows, keeps the rest attached, and is idempotent")
    func retiresOnlyTheRulesRows() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let first = FolderSweepArtifactRetirement.retire(modelContext: fixture.context)
        #expect(first.failure == nil)
        #expect(first.retiredRows == 2)
        #expect(first.retiredTaskCount == 1)
        #expect(!fixture.context.hasChanges)

        let fresh = ModelContext(fixture.container)
        let task = try #require(try fresh.fetch(FetchDescriptor<AgentTask>()).first { $0.id == fixture.task.id })
        #expect(try paths(of: task, in: fresh) == (fixture.kept + [fixture.kept.last!]).sorted())
        #expect(try fresh.fetchCount(FetchDescriptor<Artifact>(predicate: #Predicate { $0.task == nil })) == 0)
        #expect(try retirementEvents(of: fixture.task, in: fresh).count == 1)

        let again = FolderSweepArtifactRetirement.retire(modelContext: ModelContext(fixture.container))
        #expect(again.retirableRows == 0)
        #expect(again.retiredRows == 0)
        #expect(try retirementEvents(of: fixture.task, in: ModelContext(fixture.container)).count == 1)
        // Rows are retired, files are not.
        for path in fixture.retired {
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test("A task with a run record that does not read keeps every row")
    func unreadableRunRecordKeepsTheTask() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let later = TaskRun(task: fixture.task)
        later.startedAt = Self.date(3_000)
        later.completedAt = Self.date(3_100)
        later.status = .completed
        later.fileChangesJSON = "[{\"path\": "
        fixture.context.insert(later)
        try fixture.context.save()
        let before = try paths(of: fixture.task, in: fixture.context)

        let report = FolderSweepArtifactRetirement.retire(modelContext: fixture.context)

        #expect(report.failure == nil)
        #expect(report.unreadableTaskCount == 1)
        #expect(report.retirableRows == 0)
        #expect(report.retiredRows == 0)
        let fresh = ModelContext(fixture.container)
        #expect(try paths(of: fixture.task, in: fresh) == before)
        #expect(try retirementEvents(of: fixture.task, in: fresh).isEmpty)
    }

    /// A file in the task folder, dated long before the fixture's run, with
    /// a late plain row that alone would be retired.
    private func lateFile(_ relative: String, in fixture: Fixture) throws -> String {
        let path = fixture.taskFolder + "/" + relative
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "# \(relative)".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.creationDate: Self.date(10), .modificationDate: Self.date(10)], ofItemAtPath: path)
        let row = Artifact(task: fixture.task, type: "markdown", path: path)
        row.createdAt = Self.date(2_100)
        fixture.context.insert(row)
        return path
    }

    @Test("A relative path, in a row or in a run's record, keeps the rows of every file it can name")
    func relativePathsKeepTheirFiles() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = fixture.root.path + "/"
        func underWorkspace(_ path: String) throws -> String {
            try #require(path.hasPrefix(workspace) ? String(path.dropFirst(workspace.count)) : nil)
        }
        // A later version and a first version stored relative to the
        // workspace, as old rows were.
        let laterVersion = try lateFile("named/later.md", in: fixture)
        let stored = Artifact(task: fixture.task, type: "markdown", path: try underWorkspace(laterVersion))
        stored.version = 2
        stored.createdAt = Self.date(2_200)
        fixture.context.insert(stored)
        let firstVersion = try lateFile("named/first.md", in: fixture)
        let storedFirst = Artifact(task: fixture.task, type: "markdown", path: try underWorkspace(firstVersion))
        storedFirst.createdAt = Self.date(2_100)
        fixture.context.insert(storedFirst)
        // An observed change, relative to the task folder.
        let observed = try lateFile("named/observed.md", in: fixture)
        let run = try #require(try fixture.context.fetch(FetchDescriptor<TaskRun>()).first)
        run.appendFileChange(StoredFileChange(
            path: "named/observed.md", changeType: "discovered", timestamp: run.startedAt))
        try fixture.context.save()

        let report = FolderSweepArtifactRetirement.retire(modelContext: fixture.context)

        #expect(report.failure == nil)
        #expect(report.retiredRows == 2)
        let left = try paths(of: fixture.task, in: ModelContext(fixture.container))
        for path in [laterVersion, firstVersion, observed] {
            #expect(left.contains(path))
        }
    }

    @Test("A row reached through a link below the folder keeps the rows of the file it names")
    func linkedRowsKeepTheirTargets() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let later = try lateFile("real/later.md", in: fixture)
        let shown = try lateFile("real/shown.md", in: fixture)
        // `alias` links to `real`, inside the task folder. Under it: a later
        // version, and a first version the ledger shows under the run.
        try FileManager.default.createSymbolicLink(
            atPath: fixture.taskFolder + "/alias", withDestinationPath: fixture.taskFolder + "/real")
        let version = Artifact(task: fixture.task, type: "markdown", path: fixture.taskFolder + "/alias/later.md")
        version.version = 2
        version.createdAt = Self.date(2_200)
        fixture.context.insert(version)
        let linkedShown = Artifact(task: fixture.task, type: "markdown", path: fixture.taskFolder + "/alias/shown.md")
        linkedShown.createdAt = Self.date(1_500)
        fixture.context.insert(linkedShown)
        try fixture.context.save()

        let report = FolderSweepArtifactRetirement.retire(modelContext: fixture.context)

        #expect(report.failure == nil)
        #expect(report.retiredRows == 2)
        let left = try paths(of: fixture.task, in: ModelContext(fixture.container))
        #expect(left.contains(later))
        #expect(left.contains(shown))
    }

    @Test("A relative path that reaches a file through a link keeps the rows of that file")
    func relativeLinkedPathsKeepTheirTargets() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let later = try lateFile("real/later.md", in: fixture)
        let shown = try lateFile("real/shown.md", in: fixture)
        let observed = try lateFile("real/observed.md", in: fixture)
        // `alias`, in the workspace, and `inner`, in the task folder, both
        // link to `real`.
        try FileManager.default.createSymbolicLink(
            atPath: fixture.root.path + "/alias", withDestinationPath: fixture.taskFolder + "/real")
        try FileManager.default.createSymbolicLink(
            atPath: fixture.taskFolder + "/inner", withDestinationPath: fixture.taskFolder + "/real")
        // Stored relative to the workspace: a later version, and a first
        // version.
        let version = Artifact(task: fixture.task, type: "markdown", path: "alias/later.md")
        version.version = 2
        version.createdAt = Self.date(2_200)
        fixture.context.insert(version)
        let relativeShown = Artifact(task: fixture.task, type: "markdown", path: "alias/shown.md")
        relativeShown.createdAt = Self.date(2_100)
        fixture.context.insert(relativeShown)
        // Recorded relative to the task folder.
        let run = try #require(try fixture.context.fetch(FetchDescriptor<TaskRun>()).first)
        run.appendFileChange(StoredFileChange(
            path: "inner/observed.md", changeType: "discovered", timestamp: run.startedAt))
        try fixture.context.save()

        let report = FolderSweepArtifactRetirement.retire(modelContext: fixture.context)

        #expect(report.failure == nil)
        #expect(report.retiredRows == 2)
        let left = try paths(of: fixture.task, in: ModelContext(fixture.container))
        for path in [later, shown, observed] {
            #expect(left.contains(path))
        }
    }

    @Test("A task whose folder is reached through a link keeps every row")
    func linkedTaskFolderKeepsItsRows() throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        Self.retainedContainers.append(container)
        let context = ModelContext(container)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-sweep-link-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link").path,
            withDestinationPath: root.appendingPathComponent("real").path)
        let workspace = Workspace(name: "Linked", primaryPath: root.appendingPathComponent("link").path)
        let task = AgentTask(title: "Analysis", goal: "Write the report", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        let taskFolder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        let run = TaskRun(task: task)
        run.startedAt = Self.date(1_000)
        run.completedAt = Self.date(2_000)
        run.status = .completed
        context.insert(run)
        // A late row for a file the folder holds: retired, were the folder
        // reached without the link.
        let path = taskFolder + "/late.md"
        try "# Late".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.creationDate: Self.date(10), .modificationDate: Self.date(10)], ofItemAtPath: path)
        let row = Artifact(task: task, type: "markdown", path: path)
        row.createdAt = Self.date(2_100)
        context.insert(row)
        try context.save()

        let report = FolderSweepArtifactRetirement.retire(modelContext: context)

        #expect(report.failure == nil)
        #expect(report.retirableRows == 0)
        #expect(try paths(of: task, in: ModelContext(container)) == [path])
    }

    @Test("The startup pass waits for the dependency pass and its deletions reach the store")
    func backgroundPassReachesTheStore() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let dependencies = GeneratedDependencyArtifactRetirement.retireInBackground(container: fixture.container)
        let report = await FolderSweepArtifactRetirement
            .retireInBackground(container: fixture.container, after: dependencies).value

        #expect(report.failure == nil)
        #expect(report.retiredRows == 2)
        let fresh = ModelContext(fixture.container)
        let task = try #require(try fresh.fetch(FetchDescriptor<AgentTask>()).first { $0.id == fixture.task.id })
        #expect(try paths(of: task, in: fresh) == (fixture.kept + [fixture.kept.last!]).sorted())
    }
}
