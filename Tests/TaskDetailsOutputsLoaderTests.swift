import AppKit
import Foundation
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Task details: when the outputs are read")
@MainActor
struct TaskDetailsOutputsLoaderTests {
    /// Reads and pauses that end when the test says so.
    private actor Desk {
        private(set) var asked: [UUID] = []
        private(set) var pauses: [Duration] = []
        private var reads: [CheckedContinuation<Void, Never>] = []
        private var sleeps: [CheckedContinuation<Void, Never>] = []

        func read(_ request: TaskDetailsOutputsLoader.Request) async -> TaskDetailsOutputsLoader.Files {
            asked.append(request.scope.taskID)
            let number = asked.count
            await withCheckedContinuation { reads.append($0) }
            return .init(outputs: .init(files: [.init(path: "/out/\(number).md", destination: .files)]))
        }

        func sleep(_ duration: Duration) async {
            pauses.append(duration)
            await withCheckedContinuation { sleeps.append($0) }
        }

        func finishReads() { reads.forEach { $0.resume() }; reads = [] }
        func finishPauses() { sleeps.forEach { $0.resume() }; sleeps = [] }
    }

    private func loader(_ desk: Desk) -> TaskDetailsOutputsLoader {
        TaskDetailsOutputsLoader(
            read: { await desk.read($0) },
            sleep: { await desk.sleep($0); try Task.checkCancellation() }
        )
    }

    private func reads(_ count: Int, on desk: Desk) async -> Bool {
        for _ in 0..<2_000 {
            if await desk.asked.count == count { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private func pauses(_ count: Int, on desk: Desk) async -> Bool {
        for _ in 0..<2_000 {
            if await desk.pauses.count == count { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test("Files that arrive after the person went to another task are dropped")
    func changeOfTask() async throws {
        let fixture = try TaskDetailsFixture()
        let first = try fixture.task("First")
        let second = try fixture.task("Second")
        let desk = Desk()
        let loader = loader(desk)

        loader.taskChanged(first)
        #expect(await reads(1, on: desk))
        loader.taskChanged(second)
        #expect(await reads(2, on: desk))
        #expect(await desk.asked == [first.id, second.id])
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: second) != nil })
        #expect(loader.files(of: second)?.outputs.files.map(\.path) == ["/out/2.md"])
        #expect(loader.files(of: first) == nil)

        // Back at the first task, the files of the second are not shown.
        loader.taskChanged(first)
        #expect(loader.files(of: second) == nil)
        #expect(loader.files(of: first) == nil)
        #expect(await reads(3, on: desk))
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: first) != nil })
    }

    @Test("The many writes of a streamed answer are one read, after a pause")
    func streaming() async throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Runs")
        let desk = Desk()
        let loader = loader(desk)
        loader.taskChanged(task)
        #expect(await reads(1, on: desk))
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task) != nil })

        for _ in 0..<100 { loader.taskChanged(task) }
        #expect(await pauses(1, on: desk))
        #expect(await desk.asked.count == 1)
        await desk.finishPauses()
        #expect(await reads(2, on: desk))

        // A write while the files are read can be missing in them.
        for _ in 0..<100 { loader.taskChanged(task) }
        await desk.finishReads()
        #expect(await pauses(2, on: desk))
        await desk.finishPauses()
        #expect(await reads(3, on: desk))
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task)?.outputs.files.first?.path == "/out/3.md" })
        #expect(await desk.pauses.count == 2)
    }

    @Test("A task that ends is read at once")
    func changeOfStatus() async throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Runs")
        task.status = .running
        let desk = Desk()
        let loader = loader(desk)
        loader.taskChanged(task)
        #expect(await reads(1, on: desk))
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task) != nil })

        loader.taskChanged(task)
        #expect(await pauses(1, on: desk))
        task.status = .completed
        loader.taskChanged(task)
        #expect(await reads(2, on: desk))
        await desk.finishPauses()
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task)?.outputs.files.first?.path == "/out/2.md" })
        #expect(await desk.asked.count == 2)
    }

    @Test("Nothing is read while nobody looks, and a task that comes back shows its files and is read again")
    func stopped() async throws {
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Runs")
        let desk = Desk()
        let loader = loader(desk)
        loader.taskChanged(task)
        #expect(await reads(1, on: desk))
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task) != nil })

        loader.taskChanged(task)
        #expect(await pauses(1, on: desk))
        loader.stop()
        await desk.finishPauses()
        for _ in 0..<50 { await Task.yield() }
        #expect(await desk.asked.count == 1)
        #expect(loader.files(of: task)?.outputs.files.map(\.path) == ["/out/1.md"])

        loader.taskChanged(task)
        #expect(await reads(2, on: desk))
        #expect(loader.files(of: task)?.outputs.files.map(\.path) == ["/out/1.md"])
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task)?.outputs.files.first?.path == "/out/2.md" })
    }

    @Test("A slow folder is read less often")
    func pauseLength() {
        #expect(TaskDetailsOutputsLoader.pause(afterReadOf: .milliseconds(20)) == .seconds(3))
        #expect(TaskDetailsOutputsLoader.pause(afterReadOf: .seconds(2)) == .seconds(20))
    }

    @Test("A deleted task is not read")
    func deletedTask() async throws {
        let fixture = try TaskDetailsFixture()
        let gone = try fixture.task("Gone")
        let other = try fixture.task("Other")
        let desk = Desk()
        let loader = loader(desk)
        fixture.context.delete(gone)
        try fixture.context.save()
        loader.taskChanged(gone)
        loader.taskChanged(other)
        #expect(await reads(1, on: desk))
        #expect(await desk.asked == [other.id])
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: other) != nil })
    }

    @Test("A task that waits for its first run has a folder to open, and one without a workspace has none")
    func folderBeforeTheFirstRun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-details-folder-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try TaskDetailsFixture(primaryPath: root.path)
        let task = try fixture.task("Waits")
        #expect(TaskDetailsFiles.existingFolder(of: task) == nil)

        let folder = try TaskWorkspaceAccess(task: task).ensureTaskFolder()
        #expect(task.runs.isEmpty)
        #expect(TaskDetailsFiles.existingFolder(of: task) == folder)

        task.workspace = nil
        #expect(TaskDetailsFiles.existingFolder(of: task) == nil)
    }

    @Test("The details of a task without a workspace have its attachments")
    func withoutAWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-details-alone-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let brief = root.appendingPathComponent("brief.pdf").path
        try "brief".write(toFile: brief, atomically: true, encoding: .utf8)
        let fixture = try TaskDetailsFixture()
        let task = try fixture.task("Alone")
        task.workspace = nil
        task.inputs = [brief]
        try fixture.context.save()

        let model = TaskDetailsModel()
        let host = NSHostingView(rootView: TaskDetailsColumn(
            task: task, workspace: nil, sshReloadTrigger: 0, model: model, actions: TaskDetailsActions()
        ).modelContainer(fixture.container))
        host.frame = NSRect(x: 0, y: 0, width: TaskDetailsColumn.width, height: 600)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: TaskDetailsColumn.width, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        #expect(await TaskDetailsFixture.wait { model.outputs.files(of: task) != nil })
        let files = try #require(model.outputs.files(of: task))
        #expect(files.attached.map(\.name) == ["brief.pdf"])
        #expect(files.attached.first?.canBeRemoved(isDraft: false, isArchived: false) == true)
        #expect(files.folder == nil)
    }

    @Test("One read finds the files of the task, what was attached, its folder and its last run")
    func wholeRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("astra-details-read-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try TaskDetailsFixture(primaryPath: root.path)
        let task = try fixture.task("Report")
        let copy = try fixture.task("Imported copy")
        copy.id = task.id
        let folder = WorkspaceFileLayout.taskFolder(workspacePath: root.path, taskID: task.id)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let report = folder + "/report.md", brief = root.path + "/brief.pdf"
        for path in [report, brief] { try "text".write(toFile: path, atomically: true, encoding: .utf8) }
        task.inputs = [brief, "Only words"]
        let start = Date(timeIntervalSinceReferenceDate: 0)
        func run(of task: AgentTask, after seconds: Double, tokens: Int) {
            let run = TaskRun(task: task)
            run.startedAt = start.addingTimeInterval(seconds)
            run.completedAt = run.startedAt.addingTimeInterval(21)
            run.inputTokens = tokens
            fixture.context.insert(run)
        }
        run(of: task, after: 100, tokens: 85_800)
        run(of: task, after: 0, tokens: 1)
        run(of: copy, after: 200, tokens: 2)
        try fixture.context.save()

        let files = try await TaskDetailsOutputsLoader.readFiles(.init(
            scope: .init(task: task), inputs: task.inputs, workspacePath: root.path, container: fixture.container
        ))
        #expect(files.outputs.files.map { ($0.path as NSString).lastPathComponent } == ["report.md"])
        #expect(files.attached.map(\.name) == ["brief.pdf"])
        #expect(files.folder == folder)
        #expect(files.lastRun == .init(
            startedAt: start.addingTimeInterval(100), completedAt: start.addingTimeInterval(121), inputTokens: 85_800
        ))

        try FileManager.default.removeItem(atPath: folder)
        let without = try await TaskDetailsOutputsLoader.readFiles(.init(
            scope: .init(task: task), inputs: [], workspacePath: root.path, container: fixture.container
        ))
        #expect(without.folder == nil)
        #expect(without.attached.isEmpty)
    }
}
