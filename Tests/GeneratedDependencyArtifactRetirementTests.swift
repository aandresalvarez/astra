import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// Startup maintenance retires artifact rows of files inside generated
/// dependency folders, and nothing else.
@Suite("Generated dependency artifact rows are retired at startup")
@MainActor
struct GeneratedDependencyArtifactRetirementTests {
    private struct Fixture {
        let container: ModelContainer
        let context: ModelContext
        let root: URL
        let task: AgentTask
        let taskFolder: String
        let retired: [String]
        let kept: [String]
    }

    private func makeFixture() throws -> Fixture {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        Self.retainedContainers.append(container)
        let context = ModelContext(container)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("astra-dependency-rows-\(UUID().uuidString)", isDirectory: true)
        let workspace = Workspace(name: "Dependency rows", primaryPath: root.path)
        let task = AgentTask(title: "Python env", goal: "Set up the environment", workspace: workspace)
        let repository = root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent)-repo").path
        task.executionRootPath = repository
        context.insert(workspace)
        context.insert(task)
        let taskFolder = TaskWorkspaceAccess(task: task).taskFolder
        try FileManager.default.createDirectory(atPath: taskFolder, withIntermediateDirectories: true)
        let resolvedTaskFolder = URL(fileURLWithPath: taskFolder).resolvingSymlinksInPath().path

        let retired = [
            taskFolder + "/.venv/lib/python3.12/site-packages/pkg/__init__.py",
            taskFolder + "/app/node_modules/left-pad/index.js",
            taskFolder + "/Build/DerivedData/Info.plist",
            taskFolder + "/npm-cache/_logs/2026-06-27T05_00_31_495Z-debug-0.log",
            resolvedTaskFolder + "/.venv/bin/activate",
            root.path + "/tools/site-packages/helper.py"
        ]
        let kept = [
            taskFolder + "/report.md",
            taskFolder + "/myvenv/notes.txt",
            taskFolder + "/.venvs-are-documented-here.md",
            "/opt/shared/venv/lib/outside.py",
            // A pinned repository outside the workspace: the writer still
            // records and the capsule still shows these paths.
            repository + "/src/__pycache__/main.cpython-312.pyc"
        ]
        // A row with saved text is the only copy of that text.
        let snapshot = taskFolder + "/.venv/lib/snapshot.py"
        // A `node_modules` that links out of the workspace: the writer and the
        // capsule resolve it to the outside folder and show its files.
        let linkedOut = root.deletingLastPathComponent()
            .appendingPathComponent("\(root.lastPathComponent)-linked").path
        try FileManager.default.createDirectory(atPath: linkedOut, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root.path + "/node_modules", withDestinationPath: linkedOut)
        let throughLink = root.path + "/node_modules/report.md"
        // Resolving needs the file to exist, as it does for the writer.
        FileManager.default.createFile(atPath: linkedOut + "/report.md", contents: Data("# Report".utf8))


        let orphanTask = AgentTask(title: "No workspace", goal: "Scratch")
        context.insert(orphanTask)
        let orphanRow = Artifact(task: orphanTask, type: "py", path: "/scratch/.venv/lib/orphan.py")
        context.insert(orphanRow)

        for path in retired + kept + [throughLink] {
            context.insert(Artifact(task: task, type: "file", path: path))
        }
        context.insert(Artifact(task: task, type: "file", path: snapshot, content: "print(1)"))
        try context.save()
        return Fixture(
            container: container, context: context, root: root, task: task,
            taskFolder: taskFolder, retired: retired, kept: kept + [snapshot, throughLink]
        )
    }

    /// Never release a container a test fetched through.
    private static var retainedContainers: [ModelContainer] = []

    private func paths(of task: AgentTask, in context: ModelContext) throws -> Set<String> {
        let owner = task.persistentModelID
        let rows = try context.fetch(FetchDescriptor<Artifact>(predicate: TaskOwnerPredicate.pick(
            for: owner, in: context,
            indexed: TaskOwnerPredicate.artifacts(ownedBy: owner),
            portable: #Predicate<Artifact> { $0.task?.persistentModelID == owner })))
        return Set(rows.map(\.path))
    }

    private func removeFolders(of fixture: Fixture) {
        try? FileManager.default.removeItem(at: fixture.root)
        try? FileManager.default.removeItem(atPath: fixture.root.path + "-linked")
    }

    private func retirementEvents(of task: AgentTask, in context: ModelContext) throws -> [TaskEvent] {
        let taskID = task.id
        let info = TaskEventTypes.System.info.rawValue
        return try context.fetch(FetchDescriptor<TaskEvent>()).filter {
            $0.task?.id == taskID && $0.type == info && $0.payload.contains("generated dependency folders")
        }
    }

    @Test("A dry run counts the rows below the task's roots and deletes nothing")
    func dryRunCountsWithoutDeleting() throws {
        let fixture = try makeFixture()
        defer { removeFolders(of: fixture) }

        let report = GeneratedDependencyArtifactRetirement.retire(modelContext: fixture.context, dryRun: true)

        #expect(report.failure == nil)
        // The outside path, the repository row, the row with saved text, the
        // row through a link out of the workspace and the task without a
        // workspace match a name but are kept; the rows in a site-packages
        // inside a .venv count once.
        #expect(report.matchedRows == fixture.retired.count + 5)
        #expect(report.retirableRows == fixture.retired.count)
        #expect(report.retiredRows == 0)
        #expect(report.taskCount == 1)
        #expect(!fixture.context.hasChanges)
        #expect(try paths(of: fixture.task, in: fixture.context) == Set(fixture.retired + fixture.kept))
    }

    @Test("Retiring deletes only dependency rows, keeps the rest attached, and is idempotent")
    func retiresOnlyDependencyRows() throws {
        let fixture = try makeFixture()
        defer { removeFolders(of: fixture) }

        let first = GeneratedDependencyArtifactRetirement.retire(modelContext: fixture.context)
        #expect(first.failure == nil)
        #expect(first.retiredRows == fixture.retired.count)
        #expect(first.retiredTaskCount == 1)
        #expect(!fixture.context.hasChanges)

        let fresh = ModelContext(fixture.container)
        let task = try #require(try fresh.fetch(FetchDescriptor<AgentTask>()).first { $0.id == fixture.task.id })
        #expect(try paths(of: task, in: fresh) == Set(fixture.kept))
        // No row is left behind without its task.
        #expect(try fresh.fetchCount(FetchDescriptor<Artifact>(predicate: #Predicate { $0.task == nil })) == 0)
        #expect(try retirementEvents(of: fixture.task, in: fresh).count == 1)

        let again = GeneratedDependencyArtifactRetirement.retire(modelContext: ModelContext(fixture.container))
        #expect(again.retirableRows == 0)
        #expect(again.retiredRows == 0)
        // Nothing retired, nothing recorded.
        #expect(try retirementEvents(of: fixture.task, in: ModelContext(fixture.container)).count == 1)
        // Rows are retired, files are not: the task folder is still there.
        #expect(FileManager.default.fileExists(atPath: fixture.taskFolder))
    }

    @Test("The startup pass runs in its own context and its deletions reach the store")
    func backgroundPassReachesTheStore() async throws {
        let fixture = try makeFixture()
        defer { removeFolders(of: fixture) }

        let report = await GeneratedDependencyArtifactRetirement.retireInBackground(container: fixture.container).value

        #expect(report.failure == nil)
        #expect(report.retiredRows == fixture.retired.count)
        let fresh = ModelContext(fixture.container)
        let task = try #require(try fresh.fetch(FetchDescriptor<AgentTask>()).first { $0.id == fixture.task.id })
        #expect(try paths(of: task, in: fresh) == Set(fixture.kept))
    }

    @Test("Only the part of a path below a root is judged")
    func judgesOnlyBelowTheRoot() {
        let root = TaskOutputArtifactPathPolicy.ResolvedRoot("/Users/someone/venv/project")
        #expect(!GeneratedDependencyArtifactRetirement.isGeneratedDependencyPath(
            "/Users/someone/venv/project/report.md", roots: [root]))
        #expect(GeneratedDependencyArtifactRetirement.isGeneratedDependencyPath(
            "/Users/someone/venv/project/node_modules/x.js", roots: [root]))
        #expect(!GeneratedDependencyArtifactRetirement.isGeneratedDependencyPath(
            "/Users/someone/venv/project-other/node_modules/x.js", roots: [root]))
        #expect(!GeneratedDependencyArtifactRetirement.isGeneratedDependencyPath(
            "relative/node_modules/x.js", roots: [root]))
    }
}
