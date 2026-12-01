import Foundation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA
import ASTRACore

/// The rows are the record of what runs produced, not a mirror of the task
/// folder. In production one run that wrote a single file added 14,636 rows,
/// one for every file that had reached the folder since the last completed
/// run. These pin the bound that replaced that.
@Suite("Task artifact registration")
@MainActor
struct TaskArtifactRegistrationTests {
    @Test("A run registers the file it wrote, not the files already in the folder")
    func runRegistersOnlyWhatItWrote() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let dayAgo = Date().addingTimeInterval(-86_400)
        for index in 0..<40 {
            try fixture.write("evidence/run-\(index)/capture.json", modifiedAt: dayAgo)
        }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-60))
        let report = try fixture.write("report.md", modifiedAt: run.startedAt.addingTimeInterval(30))

        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )

        #expect(summary.discoveredFiles.count == 41)
        #expect(summary.createdArtifacts.map(\.path) == [report])
        #expect(fixture.task.artifacts.map(\.path) == [report])
        #expect(summary.auditFields["unregistered_file_count"] == "40")
        #expect(summary.auditFields["over_limit_file_count"] == "0")
    }

    @Test("A recorded change is registered even when the file keeps older dates")
    func recordedChangeIsRegisteredWhateverItsDates() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let dayAgo = Date().addingTimeInterval(-86_400)
        try fixture.write("notes/earlier.md", modifiedAt: dayAgo)
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-60))
        // An extraction that preserves modification dates: the run wrote the
        // file, and only its recorded change says so.
        let extracted = try fixture.write("data/extracted.csv", modifiedAt: dayAgo)
        run.appendFileChange(StoredFileChange(
            path: (fixture.taskFolder as NSString).appendingPathComponent("data/extracted.csv"),
            changeType: StoredFileChangeKind.write.rawValue,
            content: nil,
            oldString: nil,
            newString: nil,
            timestamp: run.startedAt.addingTimeInterval(5)
        ))

        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )

        #expect(summary.createdArtifacts.map(\.path) == [extracted])
        #expect(summary.auditFields["unregistered_file_count"] == "1")
    }

    @Test("A run adds at most the per-run limit, and a second pass adds nothing")
    func runIsCappedAcrossBothPasses() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-600))
        let limit = TaskArtifactRegistration.perRunLimit
        let extra = 10
        // Nothing reads these files: the listing carries the dates.
        let files: [TaskOutputDiscoveredFile] = (0..<(limit + extra)).map { index in
            let name = "capture-\(index).json"
            return TaskOutputDiscoveredFile(
                path: (fixture.taskFolder as NSString).appendingPathComponent(name),
                relativePath: name,
                type: "json",
                modifiedAt: run.startedAt.addingTimeInterval(Double(index + 1) * 0.1)
            )
        }
        // Compared by name: these files do not exist, and a stored path is
        // spelled with its symlinks resolved.
        let oldest = Set(files.prefix(extra).map(\.relativePath))

        let first = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            files,
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )
        #expect(first.createdArtifacts.count == limit)
        #expect(oldest.isDisjoint(with: first.createdArtifacts.map { ($0.path as NSString).lastPathComponent }))
        #expect(first.auditFields["over_limit_file_count"] == String(extra))

        // A settlement reconciles twice. The rows the first pass added are
        // the run's budget already spent, so the second has nothing to add.
        let second = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            files,
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )
        #expect(second.createdArtifacts.isEmpty)
        #expect(fixture.task.artifacts.count == limit)
        #expect(second.auditFields["over_limit_file_count"] == String(extra))
    }

    @Test("The folder-only second pass chooses nothing the first pass did not")
    func secondPassOverTheFolderAloneAddsNothing() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-600))
        let limit = TaskArtifactRegistration.perRunLimit
        let inFolder: [TaskOutputDiscoveredFile] = (0..<(limit + 50)).map { index in
            let name = "capture-\(index).json"
            return TaskOutputDiscoveredFile(
                path: (fixture.taskFolder as NSString).appendingPathComponent(name),
                relativePath: name,
                type: "json",
                modifiedAt: run.startedAt.addingTimeInterval(1)
            )
        }
        // Newer than every folder file: by date alone these would fill the
        // limit in the first pass, and the second pass never lists them.
        let inWorkspace: [TaskOutputDiscoveredFile] = (0..<100).map { index in
            let name = "build/object-\(index).o"
            return TaskOutputDiscoveredFile(
                path: (fixture.root as NSString).appendingPathComponent(name),
                relativePath: name,
                type: "file",
                modifiedAt: run.startedAt.addingTimeInterval(40)
            )
        }

        let verification = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            inFolder + inWorkspace,
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )
        #expect(verification.createdArtifacts.count == limit)

        let finalization = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            inFolder,
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )
        #expect(finalization.createdArtifacts.isEmpty)
        #expect(fixture.task.artifacts.count == limit)
    }

    @Test("A registered file that disappears between passes does not free a slot")
    func removedFileDoesNotFreeASlot() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-600))
        let limit = TaskArtifactRegistration.perRunLimit
        let files: [TaskOutputDiscoveredFile] = (0...limit).map { index in
            let name = "capture-\(index).json"
            return TaskOutputDiscoveredFile(
                path: (fixture.taskFolder as NSString).appendingPathComponent(name),
                relativePath: name,
                type: "json",
                modifiedAt: run.startedAt.addingTimeInterval(Double(index + 1) * 0.1)
            )
        }

        let verification = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            files,
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )
        #expect(verification.createdArtifacts.count == limit)
        #expect(verification.auditFields["over_limit_file_count"] == "1")

        // A validation command deletes the newest file, which has a row. The
        // file the first pass left out is now among the newest `limit`.
        let finalization = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            Array(files.dropLast()),
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )
        #expect(finalization.createdArtifacts.isEmpty)
        #expect(fixture.task.artifacts.count == limit)
        #expect(finalization.auditFields["over_limit_file_count"] == "1")
    }

    @Test("Rows a provider streamed during the run do not use up its budget")
    func streamedRowsDoNotSpendTheBudget() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-600))
        let limit = TaskArtifactRegistration.perRunLimit
        // One row per tool write, dated while the run was going.
        let streamed: [Artifact] = (0..<limit).map { index in
            let row = Artifact(
                task: fixture.task,
                type: "txt",
                path: (fixture.root as NSString).appendingPathComponent("src/edited-\(index).txt")
            )
            row.createdAt = run.startedAt.addingTimeInterval(10)
            return row
        }
        fixture.task.artifacts = streamed
        let generated: [TaskOutputDiscoveredFile] = (0..<20).map { index in
            let name = "generated-\(index).csv"
            return TaskOutputDiscoveredFile(
                path: (fixture.taskFolder as NSString).appendingPathComponent(name),
                relativePath: name,
                type: "csv",
                modifiedAt: run.startedAt.addingTimeInterval(20)
            )
        }

        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            generated,
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )

        #expect(summary.createdArtifacts.count == 20)
        #expect(summary.auditFields["over_limit_file_count"] == "0")
    }

    @Test("A listed file outside the task folder is the run's, whatever its dates")
    func listedWorkspaceFileIsRegistered() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-60))
        // Discovery lists a workspace file only when the run recorded it or
        // changed it, and a copy that keeps the source's dates is found by
        // its creation date while the listing carries the older one.
        let copied = TaskOutputDiscoveredFile(
            path: (fixture.root as NSString).appendingPathComponent("data/copied.csv"),
            relativePath: "data/copied.csv",
            type: "csv",
            modifiedAt: Date().addingTimeInterval(-86_400)
        )

        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            [copied],
            for: fixture.task,
            registering: .writtenBy(run, workspacePath: nil),
            modelContext: fixture.context
        )

        #expect(summary.createdArtifacts.map { ($0.path as NSString).lastPathComponent } == ["copied.csv"])
    }

    @Test("A caller's own list is registered up to the limit it names")
    func listedRegistrationIsBounded() throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let files: [TaskOutputDiscoveredFile] = (0..<8).map { index in
            let name = "listed-\(index).txt"
            return TaskOutputDiscoveredFile(
                path: (fixture.taskFolder as NSString).appendingPathComponent(name),
                relativePath: name,
                type: "txt"
            )
        }

        let summary = TaskArtifactPersistenceService.reconcileTaskOutputArtifacts(
            files,
            for: fixture.task,
            registering: .listed(limit: 5),
            modelContext: fixture.context
        )

        #expect(summary.createdArtifacts.map { ($0.path as NSString).lastPathComponent } == files.prefix(5).map(\.relativePath))
        #expect(summary.auditFields["over_limit_file_count"] == "3")
    }

    @Test("Deliverable verification registers the run's file and still reads the whole folder")
    func verificationRegistersOnlyTheRunsFile() async throws {
        let fixture = try ArtifactRegistrationFixture()
        defer { fixture.removeFiles() }
        let dayAgo = Date().addingTimeInterval(-86_400)
        var earlier: [String] = []
        for index in 0..<12 {
            earlier.append(try fixture.write("evidence/earlier-\(index).md", modifiedAt: dayAgo))
        }
        let run = fixture.makeRun(startedAt: Date().addingTimeInterval(-60))
        let report = try fixture.write("report.md", modifiedAt: run.startedAt.addingTimeInterval(30))

        let result = await TaskDeliverableVerificationService.evaluate(
            task: fixture.task,
            run: run,
            modelContext: fixture.context
        )

        #expect(fixture.task.artifacts.map(\.path) == [report])
        // The files nobody registered are still what verification looked at.
        #expect(Set(result.evidencePaths) == Set(earlier + [report]))
    }
}

@MainActor
private struct ArtifactRegistrationFixture {
    let root: String
    let container: ModelContainer
    let context: ModelContext
    let task: AgentTask
    let taskFolder: String

    init() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("astra-artifact-registration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = url.path
        container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
        let workspace = Workspace(name: "Artifact registration", primaryPath: root)
        task = AgentTask(title: "Write Report", goal: "Create a report artifact", workspace: workspace)
        context.insert(workspace)
        context.insert(task)
        taskFolder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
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
    @discardableResult
    func write(_ relativePath: String, modifiedAt: Date) throws -> String {
        let path = (taskFolder as NSString).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "# \(relativePath)\n\nComplete.".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: path)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func removeFiles() {
        try? FileManager.default.removeItem(atPath: root)
    }
}
