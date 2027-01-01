import Foundation
import SwiftData
import Testing
import ASTRACore
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

@Suite("Run a routine now")
@MainActor
struct RoutineRunNowTests {
    private struct SaveFailed: Error {}

    private func runs(of routine: TaskSchedule, in fixture: RoutineFixture) throws -> [AgentTask] {
        try fixture.tasks().filter { $0.originScheduleID == routine.id }
    }

    @Test("It counts as a run and leaves the next time as it is")
    func counts() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        try fixture.context.save()
        let next = routine.nextFireDate

        let result = TaskScheduler(defaults: fixture.defaults)
            .runNow(routine, modelContext: fixture.context, taskQueue: fixture.queue)
        #expect(result == .started)
        #expect(routine.fireCount == 1)
        #expect(routine.lastFiredAt != nil)
        #expect(routine.nextFireDate == next)
        #expect(routine.isEnabled)
        let task = try #require(try runs(of: routine, in: fixture).first)
        #expect(task.status == .queued)
        #expect(task.goal == "Write the report.")
        #expect(try TaskTurnRequestRepository.requests(for: task, in: fixture.context).map(\.kind) == [.scheduled])
        #expect(!fixture.context.hasChanges)
        await fixture.finish()
    }

    @Test("A routine that is off, or had its only run, runs and stays off", arguments: [false, true])
    func off(isOnce: Bool) async throws {
        let fixture = try RoutineFixture()
        let past = Date().addingTimeInterval(-3_600)
        let routine = fixture.routine("Off", isOnce ? .once : .daily, next: past)
        routine.isEnabled = false
        let result = TaskScheduler(defaults: fixture.defaults)
            .runNow(routine, modelContext: fixture.context, taskQueue: fixture.queue)
        #expect(result == .started)
        #expect(!routine.isEnabled)
        #expect(routine.nextFireDate == past)
        #expect(try runs(of: routine, in: fixture).count == 1)
        await fixture.finish()
    }

    @Test("In an archived workspace it does not run")
    func archived() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        fixture.workspace.archivedAt = Date()
        let result = TaskScheduler(defaults: fixture.defaults)
            .runNow(routine, modelContext: fixture.context, taskQueue: fixture.queue)
        #expect(result == .refused(WorkspaceArchivedError().localizedDescription))
        #expect(routine.fireCount == 0)
        #expect(try fixture.tasks().isEmpty)
    }

    @Test("One run at a time")
    func alreadyRunning() async throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        let scheduler = TaskScheduler(defaults: fixture.defaults)
        #expect(scheduler.runNow(routine, modelContext: fixture.context, taskQueue: fixture.queue) == .started)
        #expect(scheduler.runNow(routine, modelContext: fixture.context, taskQueue: fixture.queue) == .alreadyRunning)
        #expect(routine.fireCount == 1)
        #expect(try runs(of: routine, in: fixture).count == 1)
        await fixture.finish()
    }

    @Test("A reply of a person in a task of the routine is not a run of it")
    func repliesAreNotRuns() async throws {
        let fixture = try RoutineFixture()
        let growing = fixture.routine("Grows")
        let first = fixture.run(of: growing, answer: "Done")
        RoutineThread.adopt(first, for: growing)
        first.status = .running
        let separate = fixture.routine("Separate", answers: .newTask)
        let earlier = fixture.run(of: separate, answer: "Done")
        fixture.markDelivered(earlier, of: separate)
        earlier.status = .running
        try fixture.context.save()

        let scheduler = TaskScheduler(defaults: fixture.defaults)
        #expect(scheduler.runNow(growing, modelContext: fixture.context, taskQueue: fixture.queue) == .started)
        #expect(scheduler.runNow(separate, modelContext: fixture.context, taskQueue: fixture.queue) == .started)
        await fixture.finish()
    }

    @Test("A run that is not saved leaves no task and the routine as it was")
    func notSaved() throws {
        let fixture = try RoutineFixture()
        let routine = fixture.routine()
        routine.lastFiredAt = .distantPast
        routine.fireCount = 4
        try fixture.context.save()
        let next = routine.nextFireDate
        let updated = routine.updatedAt

        let result = TaskScheduler(defaults: fixture.defaults).runNow(
            routine, modelContext: fixture.context, taskQueue: fixture.queue, persist: { throw SaveFailed() }
        )
        #expect(result == .refused("ASTRA could not save the run, so it did not start."))
        #expect(routine.lastFiredAt == .distantPast)
        #expect(routine.fireCount == 4)
        #expect(routine.nextFireDate == next)
        #expect(routine.updatedAt == updated)
        #expect(try fixture.tasks().isEmpty)
        #expect(!fixture.queue.hasProcessingLoop)
    }

    @Test("A single run that the clock could not save is not lost")
    func onceNotSaved() throws {
        let fixture = try RoutineFixture()
        let due = Date().addingTimeInterval(-60)
        let routine = fixture.routine("Once", .once, next: due)
        try fixture.context.save()
        let isStarted = TaskScheduler(defaults: fixture.defaults).startRun(
            of: routine, startedBy: .clock, modelContext: fixture.context, taskQueue: fixture.queue,
            persist: { throw SaveFailed() }
        )
        #expect(!isStarted)
        #expect(routine.isEnabled)
        #expect(routine.nextFireDate == due)
        #expect(routine.fireCount == 0)
    }

    @Test("The clock moves the routine to its next time")
    func clock() async throws {
        let fixture = try RoutineFixture()
        let daily = fixture.routine(next: Date().addingTimeInterval(-60))
        let once = fixture.routine("Once", .once, next: Date().addingTimeInterval(-60))
        try fixture.context.save()
        TaskScheduler(defaults: fixture.defaults).checkAndFire(modelContext: fixture.context, taskQueue: fixture.queue)
        #expect(daily.fireCount == 1 && once.fireCount == 1)
        #expect(daily.nextFireDate > Date())
        #expect(daily.isEnabled && !once.isEnabled)
        await fixture.finish()
    }
}
