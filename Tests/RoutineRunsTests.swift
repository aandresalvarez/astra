import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
@testable import ASTRA

@Suite("The last runs of a routine")
@MainActor
struct RoutineRunsTests {
    private let start = Date().addingTimeInterval(-86_400)

    private func hour(_ number: Int) -> Date { start.addingTimeInterval(TimeInterval(number * 3_600)) }

    private func runs(of routine: TaskSchedule, in fixture: RoutineFixture) -> [RoutineRun] {
        var reader = RoutineRunsReader(context: fixture.context)
        return reader.runs(of: routine, limit: RoutineRunsModel.limit)
    }

    @Test("The newest four, each one once, and those that were added open the task that grows")
    func newest() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let other = fixture.routine("Other")
        fixture.run(of: other, answer: "Not here", at: hour(9))
        let tasks = (1...3).map { number in
            let task = fixture.run(of: routine, answer: "Answer \(number)", at: hour(number))
            fixture.deliver(task, of: routine)
            return task
        }
        await fixture.finish()
        // A person replied in the task that grows. That is not a run.
        fixture.add("A reply", to: tasks[0], at: Date().addingTimeInterval(60))
        #expect(runs(of: routine, in: fixture).map(\.answer) == ["Answer 3", "Answer 2", "Answer 1"])

        let found = runs(of: routine, in: fixture)
        #expect(found.map(\.ran) == tasks.reversed().map(\.persistentModelID))
        #expect(found.allSatisfy { $0.opens == tasks[0].persistentModelID })
        #expect(found.allSatisfy { $0.state == .finished })
        #expect(found.map(\.date) == [hour(3), hour(2), hour(1)])

        for number in 4...6 { fixture.run(of: routine, answer: "Answer \(number)", at: hour(number)) }
        #expect(runs(of: routine, in: fixture).map(\.answer) == ["Answer 6", "Answer 5", "Answer 4", "Answer 3"])
    }

    @Test("Each state of a run", arguments: [
        (TaskStatus.queued, RoutineRun.State.waiting), (.running, .running), (.pendingUser, .needsPerson),
        (.completed, .finished), (.failed, .failed), (.budgetExceeded, .failed), (.cancelled, .cancelled)
    ])
    func states(status: TaskStatus, state: RoutineRun.State) throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .newTask)
        let task = fixture.task("Run", status)
        task.originScheduleID = routine.id
        let run = try #require(runs(of: routine, in: fixture).first)
        #expect(run.state == state)
        #expect(run.opens == task.persistentModelID)
        #expect(run.isActive == [.queued, .running].contains(status))
        // Closed by a person before it had an answer.
        if !task.isTerminal {
            task.isDone = true
            #expect(runs(of: routine, in: fixture).first?.state == .cancelled)
        }
    }

    @Test("A reply that goes on in the task of a run does not make the run go on")
    func replyInOwnTask() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .newTask)
        let task = fixture.run(of: routine, answer: "Done", at: hour(1))
        fixture.markDelivered(task, of: routine)
        task.status = .running
        fixture.add("", .running, to: task, at: hour(2))
        let run = try #require(runs(of: routine, in: fixture).first)
        #expect(run.state == .finished)
        #expect(run.answer == "Done")
    }

    // MARK: - Answers

    @Test("The answer is one plain line")
    func answers() {
        let marked = RoutineRunAnswers.text(from: "**Two** tickets are `open`.\n\n- The first one\n")
        #expect(marked.hasPrefix("Two tickets are open."))
        #expect(marked.hasSuffix("The first one"))
        #expect(!marked.contains("\n") && !marked.contains("*") && !marked.contains("- "))
        #expect(RoutineRunAnswers.text(from: "") == "")
        let long = RoutineRunAnswers.text(from: String(repeating: "word ", count: 4_000))
        #expect(long.count <= 201)
        #expect(long.hasSuffix("…"))
        #expect(!long.contains("\n"))
    }

    @Test("A run that failed without an answer says why, when ASTRA knows")
    func failures() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .newTask)
        fixture.run(of: routine, .failed, .failed, at: hour(1))
        fixture.run(of: routine, .failed, .failed, stopReason: .custom("sandbox_unavailable"), at: hour(2))
        fixture.run(of: routine, .budgetExceeded, .budgetExceeded, at: hour(3))
        fixture.run(of: routine, .failed, .failed, answer: "Half of it", at: hour(4))
        #expect(runs(of: routine, in: fixture).map(\.answer) == [
            "Half of it",
            "It reached its budget.",
            "ASTRA could not set up the macOS sandbox, so the run did not start.",
            "It did not finish."
        ])
    }

    // MARK: - Runs whose task is gone

    @Test("A run whose task is gone is still listed, from what the routine keeps")
    func withoutTask() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let growing = fixture.run(of: routine, answer: "One", at: hour(1))
        RoutineThread.adopt(growing, for: routine)
        func result(_ hours: Int, _ status: String, _ summary: String, _ id: UUID = UUID()) -> TaskSchedule.RunResult {
            .init(date: hour(hours), status: status, summary: summary, taskID: id.uuidString)
        }
        routine.runResults = [
            result(0, "completed", "Before the task that grows"),
            result(2, "completed", "One", growing.id),
            result(3, "failed", "No output"),
            result(4, "completed", "**Four**")
        ]
        let found = runs(of: routine, in: fixture)
        #expect(found.map(\.answer) == ["Four", "It did not finish.", "One", "Before the task that grows"])
        #expect(found.map(\.ran) == [nil, nil, growing.persistentModelID, nil])
        #expect(found.map(\.opens) == [growing.persistentModelID, growing.persistentModelID, growing.persistentModelID, nil])
        #expect(Set(found.map(\.id)).count == 4)
    }

    @Test("A task that is there but older than the listed ones is not listed twice")
    func olderTasks() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        for number in 1...6 {
            fixture.deliver(fixture.run(of: routine, answer: "\(number)", at: hour(number)), of: routine)
        }
        await fixture.finish()
        // All results have the date of today, so all are newer than the tasks.
        #expect(routine.runResults.count == 6)
        #expect(runs(of: routine, in: fixture).map(\.answer) == ["6", "5", "4", "3"])
    }

    // MARK: - The model

    private func wait(until isTrue: () -> Bool) async {
        for _ in 0..<400 where !isTrue() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("It follows the tasks it lists, and does not read for what they stream")
    func follows() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .newTask)
        let task = fixture.run(of: routine, .running, .running, at: hour(1))
        try fixture.context.save()
        let model = RoutineRunsModel()
        #expect(model.runs(of: routine).isEmpty)
        model.show(fixture.workspace, in: fixture.context)
        #expect(model.isRunning(routine))
        #expect(model.readCountForTesting == 1)

        for number in 1...5 {
            task.tokensUsed = number
            task.runs.first?.setOutput(String(repeating: "x", count: number))
            try fixture.context.save()
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.readCountForTesting == 1)

        task.runs.first?.setOutput("Done")
        task.runs.first?.status = .completed
        task.status = .completed
        try fixture.context.save()
        await wait { !model.isRunning(routine) }
        #expect(model.runs(of: routine).map(\.answer) == ["Done"])
        model.hide()
    }

    @Test("A new run and a deleted task reach the list, and nothing does when no page shows it")
    func membership() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine(answers: .newTask)
        try fixture.context.save()
        let model = RoutineRunsModel()
        model.show(fixture.workspace, in: fixture.context)
        model.show(fixture.workspace, in: fixture.context)
        model.hide()

        let task = fixture.run(of: routine, answer: "Done", at: hour(1))
        try fixture.context.save()
        await wait { !model.runs(of: routine).isEmpty }
        #expect(model.runs(of: routine).count == 1)
        #expect(TaskEventOwnership.delete(task, in: fixture.context))
        try fixture.context.save()
        await wait { model.runs(of: routine).isEmpty }
        #expect(model.runs(of: routine).isEmpty)

        model.hide()
        let reads = model.readCountForTesting
        fixture.run(of: routine, answer: "Later", at: hour(2))
        try fixture.context.save()
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.readCountForTesting == reads)
    }

    /// macOS 14 does not announce every save.
    @Test("A routine that is made while the page is open counts before it is saved")
    func newRoutine() async throws {
        let fixture = try RoutineFixture()
        fixture.routine(answers: .newTask)
        try fixture.context.save()
        let model = RoutineRunsModel()
        model.show(fixture.workspace, in: fixture.context)
        let added = fixture.routine("Added", answers: .newTask)
        fixture.workspace.noteListChanged(\.schedules)
        fixture.run(of: added, .running, .running, at: hour(1))
        await wait { model.isRunning(added) }
        #expect(model.isRunning(added))
        model.hide()
    }
}
