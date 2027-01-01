import Foundation
import Testing
import ASTRAModels
@testable import ASTRA

/// Where the person is in the routines, and what they typed there.
@Suite("Pages of routines")
@MainActor
struct RoutinePagesStateTests {
    private let state = RoutinePagesState()
    private let here = UUID()
    private let elsewhere = UUID()

    private func type(_ request: String, in workspaceID: UUID) {
        var draft = state.draft(in: workspaceID) ?? RoutineDraft()
        draft.request = request
        state.setDraft(draft, in: workspaceID)
    }

    private func source(_ id: UUID, conversation: String = "What was said") -> RoutineSource {
        RoutineSource(taskID: id, title: "Weekly report", conversation: conversation)
    }

    // MARK: Pages

    @Test("Each workspace has its own page and starts with the list")
    func pagePerWorkspace() {
        let id = UUID()
        #expect(state.route(in: here) == .list)
        state.showRoutine(id, in: here)
        #expect(state.route(in: here) == .routine(id))
        #expect(state.route(in: elsewhere) == .list)
        state.showList(in: here)
        #expect(state.route(in: here) == .list)
    }

    @Test("A routine that is gone leaves its page and its text")
    func goneRoutine() throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check")
        let workspace = fixture.workspace
        state.showRoutine(routine.id, in: workspace.id)
        state.setRequest("Another request", of: routine, in: workspace.id)
        guard case .routine(let open) = state.openPage(in: workspace) else {
            Issue.record("The routine is not open")
            return
        }
        #expect(open === routine)
        #expect(state.hasUnsavedText(in: workspace))

        fixture.context.delete(routine)
        try fixture.context.save()
        guard case .list = state.openPage(in: workspace) else {
            Issue.record("The page of a routine that is gone is still open")
            return
        }
        #expect(!state.hasUnsavedText(in: workspace))
        state.forgetGone(in: workspace)
        #expect(state.route(in: workspace.id) == .list)
    }

    @Test("An archived workspace shows the list in place of a new routine, and keeps what was typed")
    func archivedWorkspaceKeepsTheDraft() throws {
        let fixture = try RoutinePagesFixture()
        let workspace = fixture.workspace
        state.showNew(in: workspace.id)
        type("List the open requests.", in: workspace.id)
        workspace.archivedAt = Date()
        guard case .list = state.openPage(in: workspace) else {
            Issue.record("A new routine is open in an archived workspace")
            return
        }
        workspace.archivedAt = nil
        guard case .new(from: nil) = state.openPage(in: workspace) else {
            Issue.record("The draft is not on screen again")
            return
        }
        #expect(state.draft(in: workspace.id)?.request == "List the open requests.")
    }

    // MARK: A new routine

    @Test("What was typed for a new routine waits, also behind the list")
    func draftIsKept() {
        state.showNew(in: here)
        #expect(state.draft(in: here) == RoutineDraft())
        type("Every morning, list the requests.", in: here)
        #expect(state.hasUnsavedDraft(in: here))

        state.showList(in: here)
        #expect(state.draft(in: here) == nil)
        #expect(state.hasUnsavedDraft(in: here))
        #expect(!state.hasUnsavedDraft(in: elsewhere))
        state.showNew(in: elsewhere)
        #expect(state.draft(in: elsewhere)?.request.isEmpty == true)

        state.showNew(in: here)
        #expect(state.draft(in: here)?.request == "Every morning, list the requests.")
    }

    @Test("A new routine without words is not kept")
    func emptyDraftIsDropped() {
        state.showNew(in: here)
        var draft = RoutineDraft()
        draft.timing.every = .week
        state.setDraft(draft, in: here)
        #expect(!state.hasUnsavedDraft(in: here))
        state.showList(in: here)
        state.showNew(in: here)
        #expect(state.draft(in: here)?.timing.every == .day)
    }

    @Test("Cancel throws the draft away")
    func cancel() {
        state.showNew(in: here)
        type("List the requests.", in: here)
        state.dropDraft(in: here)
        #expect(state.route(in: here) == .list)
        #expect(!state.hasUnsavedDraft(in: here))
        state.showNew(in: here)
        #expect(state.draft(in: here)?.request.isEmpty == true)
    }

    @Test("Saved, the page of the routine takes the place of the draft")
    func saved() throws {
        let fixture = try RoutinePagesFixture()
        let workspace = fixture.workspace, editor = RoutineEditor(modelContext: fixture.context)
        state.showNew(in: workspace.id)
        type("List the requests.", in: workspace.id)
        state.saveDraft(from: nil, in: workspace, with: editor)
        let routine = try #require(workspace.schedules.first)
        #expect(routine.goal == "List the requests.")
        #expect(state.route(in: workspace.id) == .routine(routine.id))
        #expect(!state.hasUnsavedDraft(in: workspace.id))
    }

    @Test("A draft that is not on screen is saved without a change of the page")
    func savedBehindAnotherPage() throws {
        let fixture = try RoutinePagesFixture()
        let workspace = fixture.workspace, editor = RoutineEditor(modelContext: fixture.context)
        state.showNew(in: workspace.id)
        type("List the requests.", in: workspace.id)
        state.showList(in: workspace.id)
        #expect(state.workspaceIDsWithUnsavedText == [workspace.id])
        state.saveDraft(from: nil, in: workspace, with: editor)
        #expect(workspace.schedules.count == 1)
        #expect(state.route(in: workspace.id) == .list)
        #expect(state.workspaceIDsWithUnsavedText.isEmpty)
    }

    @Test("A draft that is not saved stays, and the page says why")
    func draftNotSaved() throws {
        let fixture = try RoutinePagesFixture()
        let id = fixture.workspace.id
        state.showNew(in: id)
        type("List the requests.", in: id)
        fixture.workspace.archivedAt = Date()
        state.saveDraft(from: nil, in: fixture.workspace, with: RoutineEditor(modelContext: fixture.context))
        #expect(fixture.workspace.schedules.isEmpty)
        #expect(state.draft(in: id)?.request == "List the requests.")
        #expect(state.failure(in: id)?.contains("archived") == true)
    }

    @Test("Text that the person gave up is gone, and an open page starts again")
    func discard() throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check", request: "One"), id = fixture.workspace.id, task = UUID()
        state.setRequest("Two", of: routine, in: id)
        state.showNew(in: id)
        type("List the requests.", in: id)
        state.showNew(repeating: source(task), request: "Write the report", in: id)
        type("Write a short report", in: id)
        #expect(state.unsavedDrafts(in: id).map(\.request) == ["List the requests.", "Write a short report"])

        state.discardUnsavedText()
        #expect(state.workspaceIDsWithUnsavedText.isEmpty)
        #expect(!state.hasUnsavedText(in: fixture.workspace))
        #expect(state.request(of: routine, in: id) == "One")
        #expect(state.route(in: id) == .new(from: task))
        #expect(state.draft(in: id)?.request == "Write the report")
        state.showList(in: id)
        state.showNew(in: id)
        #expect(state.draft(in: id)?.request.isEmpty == true)
    }

    @Test("The text that came from a task is no work of the person")
    func untouchedRepeat() {
        let task = UUID()
        state.showNew(repeating: source(task), request: "Write the report", in: here)
        #expect(state.route(in: here) == .new(from: task))
        #expect(state.draft(in: here)?.name == "Weekly report")
        #expect(state.draft(in: here)?.request == "Write the report")
        #expect(!state.hasUnsavedDraft(in: here))
        state.showList(in: here)
        state.showNew(in: here)
        #expect(state.route(in: here) == .new(from: nil))
    }

    @Test("A task that repeats keeps what the person changed, and learns what was said since")
    func changedRepeat() {
        let task = UUID()
        state.showNew(repeating: source(task), request: "Write the report", in: here)
        type("Write a short report", in: here)
        state.showList(in: here)
        state.showNew(repeating: source(task, conversation: "And more"), request: "Write the report", in: here)
        #expect(state.draft(in: here)?.request == "Write a short report")
        #expect(state.draft(in: here)?.source?.conversation == "And more")

        // Another task has a page of its own.
        let other = UUID()
        state.showNew(repeating: source(other), request: "Count the errors", in: here)
        #expect(state.draft(in: here)?.request == "Count the errors")
        // "New routine" goes on with what is not saved.
        state.showNew(in: here)
        #expect(state.route(in: here) == .new(from: task))
        #expect(state.draft(in: here)?.request == "Write a short report")
    }

    // MARK: The text of a routine

    @Test("The text of an open routine waits until it is saved")
    func editedRequest() throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check", request: "One")
        let id = fixture.workspace.id
        #expect(state.request(of: routine, in: id) == "One")
        state.setRequest("Two", of: routine, in: id)
        state.showList(in: id)
        #expect(state.request(of: routine, in: id) == "Two")
        #expect(state.isEdited(routine, in: id))
        #expect(state.hasUnsavedText(in: fixture.workspace))
        #expect(routine.routineInstructions == "One")

        // The saved text again is no change.
        state.setRequest("One", of: routine, in: id)
        #expect(!state.isEdited(routine, in: id))
        #expect(!state.hasUnsavedText(in: fixture.workspace))
    }

    @Test("A routine with a template shows the text that its runs use")
    func templateRequest() throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.templateRoutine()
        let id = fixture.workspace.id
        #expect(state.request(of: routine, in: id) == routine.requestText)
        // The text on the page is no change, and any other one is.
        state.setRequest(routine.requestText, of: routine, in: id)
        #expect(!state.isEdited(routine, in: id))
        state.setRequest(routine.routineInstructions, of: routine, in: id)
        #expect(state.isEdited(routine, in: id) == (routine.requestText != routine.routineInstructions))
    }

    @Test("An empty request is not saved, and stays on the page")
    func emptyRequest() throws {
        let fixture = try RoutinePagesFixture()
        let routine = try fixture.routine("Morning check", request: "One")
        let id = fixture.workspace.id
        let editor = RoutineEditor(modelContext: fixture.context)
        state.setRequest(" \n", of: routine, in: id)
        state.saveRequest(of: routine, in: id, with: editor)
        #expect(state.isEdited(routine, in: id))
        #expect(routine.routineInstructions == "One")
        state.setRequest("Two", of: routine, in: id)
        state.saveRequest(of: routine, in: id, with: editor)
        #expect(!state.isEdited(routine, in: id))
        #expect(state.failure(in: id) == nil)
    }

    // MARK: Failures

    private struct Refusal: LocalizedError {
        var errorDescription: String? { "The disk is full." }
    }

    @Test("What was not saved is said once, and the control takes its old value")
    func failure() {
        let before = state.failureCount
        #expect(!state.change(in: here) { throw Refusal() })
        #expect(state.failure(in: here) == "The change was not saved. The disk is full.")
        #expect(state.failure(in: elsewhere) == nil)
        #expect(state.failureCount == before + 1)
        #expect(state.change(in: here) {})
        #expect(state.failure(in: here) == nil)
        #expect(state.failureCount == before + 1)
    }

    @Test("A failure that nobody saw waits for the next page")
    func lateFailure() {
        state.fail("The name was not saved.", in: here)
        state.showList(in: here)
        #expect(state.failure(in: here) != nil)
        state.sawFailure(in: here)
        state.showRoutine(UUID(), in: here)
        #expect(state.failure(in: here) == nil)
    }
}
