import CoreGraphics
import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

/// The row over the page of a routine.
@Suite("Header of a routine")
@MainActor
struct RoutineHeaderTests {
    private func header(
        _ page: RoutineOpenPage, isArchived: Bool = false, isRunning: Bool = false, isStopped: Bool = false
    ) -> WorkspaceHeaderRoutine? {
        WorkspaceHeaderRoutine(page, isArchived: isArchived, isRunning: { _ in isRunning }, isStopped: { _ in isStopped })
    }

    @Test("The list keeps the row with the sections")
    func list() {
        #expect(header(.list) == nil)
        var model = WorkspaceHeaderModel(workspaceID: UUID(), workspaceName: "Sample data")
        #expect(model.steps == WorkspaceHeaderStep.sections)
        model.openRoutine = header(.new(from: nil))
        #expect(model.steps == WorkspaceHeaderStep.routine)
        let task = AgentTask(title: "Weekly report", goal: "Write it")
        model.openTask = WorkspaceHeaderTask(task: task)
        #expect(model.steps == WorkspaceHeaderStep.task)
    }

    @Test("A new routine has a title and nothing to run")
    func newRoutine() {
        #expect(header(.new(from: nil)) == WorkspaceHeaderRoutine(id: nil, title: "New routine"))
        #expect(header(.new(from: UUID())) == WorkspaceHeaderRoutine(id: nil, title: "Repeat this task"))
    }

    @Test("Run now waits while a run goes on or a capability is broken")
    func runNow() {
        let routine = TaskSchedule(name: "Morning check")
        #expect(header(.routine(routine)) == WorkspaceHeaderRoutine(id: routine.id, title: "Morning check", runNow: .ready))
        #expect(header(.routine(routine), isRunning: true)?.runNow == .running)
        #expect(header(.routine(routine), isStopped: true)?.runNow == .stopped)
        #expect(header(.routine(routine), isRunning: true, isStopped: true)?.runNow == .running)
        // One that is off runs once, now, as any other.
        routine.isEnabled = false
        #expect(header(.routine(routine))?.runNow == .ready)
    }

    @Test("In an archived workspace there is nothing to run")
    func archived() {
        let routine = TaskSchedule(name: "Morning check")
        let open = header(.routine(routine), isArchived: true, isRunning: true)
        #expect(open?.title == "Morning check")
        #expect(open?.runNow == nil)
    }

    @Test("The button says what it does, or why it does nothing")
    func words() {
        typealias RunNow = WorkspaceHeaderRoutine.RunNow
        #expect(RunNow.ready.title == "Run now")
        #expect(RunNow.ready.symbolName == "play")
        #expect(RunNow.ready.help == "Run this routine once, now")
        #expect(RunNow.running.title == "Running")
        #expect(RunNow.stopped.title == "Run now")
        #expect(Set([RunNow.ready, .running, .stopped].map(\.help)).count == 3)
    }

    @Test("In a narrow window the words of buttons go before the name of the workspace")
    func stepOrder() throws {
        let steps = WorkspaceHeaderStep.routine
        let shortTitle = try #require(steps.firstIndex { $0.taskTitleWidth < steps[0].taskTitleWidth })
        let noWords = try #require(steps.firstIndex { !$0.showsButtonWords })
        let noName = try #require(steps.firstIndex { $0.workspaceNameWidth == nil })
        #expect(shortTitle < noWords)
        #expect(noWords < noName)
        #expect(steps.allSatisfy { $0.taskTitleWidth > 0 })
    }
}
