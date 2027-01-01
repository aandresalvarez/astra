import Foundation
import SwiftData
import Testing
import ASTRAModels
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
            return .init(files: [.init(path: "/out/\(number).md", destination: .files)])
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
        #expect(loader.files(of: second)?.files.map(\.path) == ["/out/2.md"])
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
        #expect(await TaskDetailsFixture.wait { loader.files(of: task)?.files.first?.path == "/out/3.md" })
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
        #expect(await TaskDetailsFixture.wait { loader.files(of: task)?.files.first?.path == "/out/2.md" })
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
        #expect(loader.files(of: task)?.files.map(\.path) == ["/out/1.md"])

        loader.taskChanged(task)
        #expect(await reads(2, on: desk))
        #expect(loader.files(of: task)?.files.map(\.path) == ["/out/1.md"])
        await desk.finishReads()
        #expect(await TaskDetailsFixture.wait { loader.files(of: task)?.files.first?.path == "/out/2.md" })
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
}
