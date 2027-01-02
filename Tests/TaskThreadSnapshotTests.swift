import Testing
import AppKit
import SwiftUI
import ASTRAModels
@testable import ASTRA
import ASTRACore

// MARK: - TaskThreadSnapshot

@Suite("TaskThreadSnapshot")
struct TaskThreadSnapshotTests {

    @Test("visibleEventCount excludes high-frequency streaming-delta types and is correct regardless of array order")
    func visibleEventCountIsCorrectRegardlessOfOrder() {
        let task = makeTask(status: .running)
        let run = TaskRun(task: task)
        task.runs.append(run)

        var expectedVisibleCount = 0
        let typeCycle: [String] = ["agent.response", "tool.use", "agent.thinking", "tool.result", "agent.response"]
        var events: [TaskEvent] = []

        for i in 0..<200 {
            let type = typeCycle[i % typeCycle.count]
            let event = makeEvent(task: task, type: type, payload: "chunk \(i)", timestamp: Date(timeIntervalSince1970: Double(i)), run: run)
            events.append(event)
            if type != "agent.response" && type != "agent.thinking" {
                expectedVisibleCount += 1
            }
        }

        // A plain full scan must be correct no matter what order SwiftData hands the array back
        // in — try both the natural order and a shuffled one.
        task.events = events
        #expect(TaskThreadSnapshotTrigger(task: task).visibleEventCount == expectedVisibleCount)

        task.events = events.shuffled()
        #expect(TaskThreadSnapshotTrigger(task: task).visibleEventCount == expectedVisibleCount)
    }

    @Test("visibleEventCount reflects events inserted anywhere in the array, not just at the tail")
    func visibleEventCountReflectsMidArrayInsertion() {
        let task = makeTask(status: .running)
        let run = TaskRun(task: task)
        task.runs.append(run)

        let e1 = makeEvent(task: task, type: "tool.use", payload: "e1", timestamp: Date(timeIntervalSince1970: 0), run: run)
        let e2 = makeEvent(task: task, type: "tool.use", payload: "e2", timestamp: Date(timeIntervalSince1970: 1), run: run)
        let e3 = makeEvent(task: task, type: "tool.use", payload: "e3", timestamp: Date(timeIntervalSince1970: 2), run: run)
        task.events = [e1, e2, e3]
        #expect(TaskThreadSnapshotTrigger(task: task).visibleEventCount == 3)

        // Simulates `AgentEventRecorder` inserting a new event through the model
        // context such that the relationship array comes back with the new
        // event landing BEFORE what a naive "new events are appended at the
        // tail" assumption would expect.
        let e4 = makeEvent(task: task, type: "tool.result", payload: "e4", timestamp: Date(timeIntervalSince1970: 1.5), run: run)
        task.events = [e1, e2, e4, e3]
        #expect(TaskThreadSnapshotTrigger(task: task).visibleEventCount == 4)
    }

    @Test("Trigger equality is unaffected by reordering alone, only by count/status changes")
    func triggerEqualityUnaffectedByReorderingAlone() {
        let task = makeTask(status: .running)
        let run = TaskRun(task: task)
        task.runs.append(run)

        let e1 = makeEvent(task: task, type: "tool.use", payload: "e1", timestamp: Date(timeIntervalSince1970: 0), run: run)
        let e2 = makeEvent(task: task, type: "agent.response", payload: "e2", timestamp: Date(timeIntervalSince1970: 1), run: run)
        let e3 = makeEvent(task: task, type: "tool.result", payload: "e3", timestamp: Date(timeIntervalSince1970: 2), run: run)
        task.events = [e1, e2, e3]
        let before = TaskThreadSnapshotTrigger(task: task)

        task.events = [e3, e1, e2]
        let afterReorderOnly = TaskThreadSnapshotTrigger(task: task)
        #expect(afterReorderOnly == before, "reordering the same set of events shouldn't change the coarse trigger")

        task.events.append(makeEvent(task: task, type: "tool.use", payload: "e4", timestamp: Date(timeIntervalSince1970: 3), run: run))
        let afterRealChange = TaskThreadSnapshotTrigger(task: task)
        #expect(afterRealChange != before, "a genuinely new visible event must change the trigger")
    }
}
