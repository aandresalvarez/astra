import Foundation
import Observation
import SwiftData
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The unsaved text of the Context page, and what a save writes.
@Suite("Workspace context drafts")
@MainActor
struct WorkspaceContextDraftTests {
    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    private static func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        retained.append(container)
        return container.mainContext
    }

    private static func makeWorkspace(
        _ instructions: String = "Saved text", facts: [String] = []
    ) throws -> Workspace {
        let workspace = Workspace(name: "Example", primaryPath: "/tmp/workspace-context/main")
        workspace.instructions = instructions
        workspace.memories = facts
        try makeContext().insert(workspace)
        return workspace
    }

    private final class RecordingEditor: WorkspaceContextDraftEditor {
        private(set) var replacements = 0
        func draftTextWasReplaced() { replacements += 1 }
    }

    private struct SaveFailed: Error {}

    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    // MARK: One draft per workspace

    @Test("Each workspace keeps its own draft for as long as the app runs")
    func draftPerWorkspace() throws {
        let store = WorkspaceContextDraftStore()
        let first = try Self.makeWorkspace("First"), second = try Self.makeWorkspace("Second")

        store.draft(for: first).edit("First, changed")
        #expect(store.draft(for: second).text == "Second")
        #expect(store.hasUnsavedChanges(in: first.id))
        #expect(!store.hasUnsavedChanges(in: second.id))

        #expect(store.draft(for: first) === store.draft(for: first))
        #expect(store.draft(for: first).text == "First, changed")
        #expect(first.instructions == "First", "a draft is not saved by itself")
    }

    @Test("Going back to the saved text by hand ends the change")
    func editingBack() throws {
        let store = WorkspaceContextDraftStore()
        let workspace = try Self.makeWorkspace("Saved text")
        let draft = store.draft(for: workspace)

        draft.edit("Saved text.")
        #expect(draft.hasChangedInstructions && store.hasUnsavedChanges(in: workspace.id))
        draft.edit("Saved text")
        #expect(!draft.hasChangedInstructions && !store.hasUnsavedChanges(in: workspace.id))
        // A save trims, so an empty line at the end is nothing to save.
        draft.edit("Saved text\n\n")
        #expect(!draft.hasChangedInstructions)
    }

    @Test("A key that changes nothing on screen runs no view")
    func typingIsNotObserved() {
        let draft = WorkspaceContextDraft(savedText: "Text")
        draft.edit("Text1")
        let changes = Counter()
        withObservationTracking {
            _ = (draft.text, draft.hasUnsavedChanges, draft.isEmpty, draft.lengthNotice, draft.conflictingText, draft.note)
        } onChange: { changes.value += 1 }

        draft.edit("Text12")
        draft.edit("Text123")
        #expect(changes.value == 0)
        draft.edit("Text")
        #expect(changes.value == 1)
    }

    // MARK: Save and cancel

    @Test("Save writes the draft, trimmed, and tells the app once")
    func save() throws {
        let workspace = try Self.makeWorkspace("Saved text")
        workspace.updatedAt = .distantPast
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        var commits: [UUID] = []
        let saver = WorkspaceContextSaver(workspace: workspace) { commits.append($0.id) }

        #expect(!saver.saveInstructions(of: draft), "there is nothing to save yet")
        #expect(commits.isEmpty)

        draft.edit("New *text*\n")
        #expect(saver.saveInstructions(of: draft))
        #expect(workspace.instructions == "New *text*")
        #expect(workspace.updatedAt > .distantPast)
        #expect(commits == [workspace.id])
        #expect(!draft.hasUnsavedChanges)
        #expect(draft.note == .saved)
        #expect(draft.text == "New *text*\n", "a save does not touch the text under the cursor")

        // The page hears about its own save as a change of the workspace.
        draft.savedTextChanged(to: workspace.instructions)
        #expect(draft.conflictingText == nil && draft.note == .saved)
        draft.edit("New *text*, again")
        #expect(draft.note == nil)
    }

    @Test("A save is in the store before the page says so")
    func saveIsNotDelayed() throws {
        let context = try Self.makeContext()
        let workspace = Workspace(name: "Example", primaryPath: "")
        context.insert(workspace)
        try context.save()
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        draft.edit("New text")
        #expect(WorkspaceContextSaver(workspace: workspace, modelContext: context).saveInstructions(of: draft))
        #expect(draft.note == .saved)
        #expect(!context.hasChanges)
    }

    @Test("A change that cannot be saved stays in the draft, and the workspace is as it was")
    func failedSave() throws {
        let workspace = try Self.makeWorkspace("Saved text", facts: ["One"])
        workspace.updatedAt = .distantPast
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        var fails = true
        let saver = WorkspaceContextSaver(workspace: workspace) { _ in
            if fails { throw SaveFailed() }
        }
        draft.edit("New text")
        draft.openFact(WorkspaceContextFactEdit(opening: "One", at: 0))
        draft.editFact("One, changed")

        #expect(!saver.saveInstructions(of: draft))
        #expect(draft.text == "New text" && draft.hasChangedInstructions && draft.note == nil)
        saver.saveFact(of: draft)
        #expect(draft.fact?.text == "One, changed")
        saver.removeFact("One", at: 0, closing: draft)
        #expect(draft.fact != nil)
        #expect(draft.failedSaves == 3)
        #expect(workspace.instructions == "Saved text")
        #expect(workspace.memories == ["One"])
        #expect(workspace.updatedAt == .distantPast)

        // The next try asks no question about a text from somewhere else.
        fails = false
        #expect(saver.saveInstructions(of: draft))
        #expect(draft.failedSaves == 2 && draft.conflictingText == nil && draft.note == .saved)
        saver.saveFact(of: draft)
        #expect(draft.failedSaves == 0)
        #expect(workspace.instructions == "New text")
        #expect(workspace.memories == ["One, changed"])
        #expect(!draft.hasUnsavedChanges)
    }

    @Test("Closing a fact leaves the notice about the instructions")
    func factLeavesTheNotice() throws {
        let workspace = try Self.makeWorkspace("Saved text", facts: ["One"])
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        draft.edit("New text")
        WorkspaceContextSaver(workspace: workspace) { _ in throw SaveFailed() }.saveInstructions(of: draft)
        draft.openFact(WorkspaceContextFactEdit(opening: "One", at: 0))
        draft.closeFact()
        #expect(draft.failedSaves == 1)
        draft.hideFailedSaves()
        #expect(draft.failedSaves == 0 && draft.text == "New text")
    }

    @Test("Cancel takes the notice of a failed save away")
    func cancelAfterFailedSave() throws {
        let workspace = try Self.makeWorkspace("Saved text")
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        draft.edit("New text")
        WorkspaceContextSaver(workspace: workspace) { _ in throw SaveFailed() }.saveInstructions(of: draft)
        #expect(draft.failedSaves == 1)
        draft.cancel()
        #expect(draft.failedSaves == 0 && draft.text == "Saved text")
    }

    @Test("A save that comes after the workspace was deleted does nothing")
    func saveAfterDeletion() throws {
        let workspace = try Self.makeWorkspace("Saved text", facts: ["One"])
        let context = try #require(workspace.modelContext)
        try context.save()
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        var commits = 0
        let saver = WorkspaceContextSaver(workspace: workspace) { _ in commits += 1 }
        draft.edit("New text")
        draft.openFact(WorkspaceContextFactEdit(opening: "One", at: 0))
        draft.editFact("One, changed")

        context.delete(workspace)
        try context.save()
        #expect(!saver.saveInstructions(of: draft))
        saver.saveFact(of: draft)
        saver.removeFact("One", at: 0, closing: draft)
        #expect(commits == 0)
    }

    @Test("Cancel goes back to the saved text, and one step brings the draft back")
    func cancel() throws {
        let workspace = try Self.makeWorkspace("Saved text")
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        let editor = RecordingEditor()
        draft.attach(editor)

        draft.edit("An hour of work", in: editor)
        #expect(editor.replacements == 0, "the editor that typed it already shows it")
        draft.cancel()
        #expect(draft.text == "Saved text" && !draft.hasUnsavedChanges)
        #expect(editor.replacements == 1)

        draft.restoreDiscardedText()
        #expect(draft.text == "An hour of work" && draft.hasUnsavedChanges)
        #expect(editor.replacements == 2)
        #expect(workspace.instructions == "Saved text")
    }

    @Test("Text typed in one window reaches the other")
    func twoEditors() {
        let draft = WorkspaceContextDraft(savedText: "Text")
        let one = RecordingEditor(), other = RecordingEditor()
        draft.attach(one)
        draft.attach(other)
        draft.edit("Text!", in: one)
        #expect(one.replacements == 0 && other.replacements == 1)
        draft.detach(other)
        draft.edit("Text!!", in: one)
        #expect(other.replacements == 1)
    }

    // MARK: A change from somewhere else

    @Test("Without a draft, the page takes over a text that changed elsewhere")
    func outsideChangeWithoutDraft() throws {
        let workspace = try Self.makeWorkspace("Saved text")
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        draft.savedTextChanged(to: "Changed elsewhere")
        #expect(draft.text == "Changed elsewhere")
        #expect(draft.conflictingText == nil && !draft.hasUnsavedChanges)
    }

    @Test("With a draft, a save writes over neither text until someone chooses")
    func conflict() throws {
        let workspace = try Self.makeWorkspace("Saved text")
        let draft = WorkspaceContextDraftStore().draft(for: workspace)
        var commits = 0
        let saver = WorkspaceContextSaver(workspace: workspace) { _ in commits += 1 }
        draft.edit("Mine")

        // The save itself finds out, even before the page does.
        workspace.instructions = "Theirs"
        #expect(!saver.saveInstructions(of: draft))
        #expect(draft.conflictingText == "Theirs")
        #expect(draft.text == "Mine" && workspace.instructions == "Theirs" && commits == 0)

        draft.keepDraft()
        #expect(draft.conflictingText == nil && draft.text == "Mine" && draft.hasUnsavedChanges)
        #expect(saver.saveInstructions(of: draft))
        #expect(workspace.instructions == "Mine" && commits == 1)
    }

    @Test("Choosing the saved text still keeps the draft one step away")
    func conflictUsingSavedText() {
        let draft = WorkspaceContextDraft(savedText: "Saved text")
        draft.edit("Mine")
        draft.savedTextChanged(to: "Theirs")
        draft.useSavedText()
        #expect(draft.text == "Theirs" && !draft.hasUnsavedChanges)
        draft.restoreDiscardedText()
        #expect(draft.text == "Mine" && draft.hasUnsavedChanges)
    }

    @Test("A conflict ends by itself when both texts are the same again", arguments: ["Mine", "Saved text"])
    func conflictResolvesItself(stored: String) {
        let draft = WorkspaceContextDraft(savedText: "Saved text")
        draft.edit("Mine")
        draft.savedTextChanged(to: "Theirs")
        #expect(draft.conflictingText == "Theirs")
        draft.savedTextChanged(to: stored)
        #expect(draft.conflictingText == nil && draft.text == "Mine")
        #expect(draft.hasUnsavedChanges == (stored != "Mine"))
    }

    // MARK: Facts

    @Test("A fact is added, changed and removed in the workspace")
    func facts() throws {
        let store = WorkspaceContextDraftStore()
        let workspace = try Self.makeWorkspace(facts: ["One", "Two"])
        let draft = store.draft(for: workspace)
        var commits = 0
        let saver = WorkspaceContextSaver(workspace: workspace) { _ in commits += 1 }

        draft.openFact(.new)
        #expect(!store.hasUnsavedChanges(in: workspace.id), "an open field with nothing in it is no change")
        draft.editFact("  Three ")
        #expect(store.hasUnsavedChanges(in: workspace.id))
        saver.saveFact(of: draft)
        #expect(workspace.memories == ["One", "Two", "Three"])
        #expect(draft.fact == nil && !store.hasUnsavedChanges(in: workspace.id))

        draft.openFact(WorkspaceContextFactEdit(opening: "Two", at: 1))
        draft.editFact("Two, changed")
        saver.saveFact(of: draft)
        #expect(workspace.memories == ["One", "Two, changed", "Three"])

        saver.removeFact("One", at: 0, closing: draft)
        #expect(workspace.memories == ["Two, changed", "Three"])
        #expect(commits == 3)

        // Nothing was changed, so nothing is written.
        draft.openFact(WorkspaceContextFactEdit(opening: "Three", at: 1))
        saver.saveFact(of: draft)
        #expect(commits == 3 && draft.fact == nil)
    }

    @Test("A fact with unsaved words is not replaced by opening another")
    func openFactStays() {
        let draft = WorkspaceContextDraft(savedText: "")
        draft.openFact(WorkspaceContextFactEdit(opening: "One", at: 0))
        draft.editFact("One, longer")
        draft.openFact(.new)
        #expect(draft.fact?.text == "One, longer")
        draft.closeFact()
        #expect(draft.fact == nil && !draft.hasUnsavedChanges)
    }

    @Test("A fact is found by its words when the list moved, and never overwrites another")
    func factsMoved() {
        var edit = WorkspaceContextFactEdit(opening: "Two", at: 1)
        edit.text = "Two, changed"
        #expect(WorkspaceContextFacts.saving(edit, in: ["Two", "Three"]) == ["Two, changed", "Three"])
        #expect(WorkspaceContextFacts.saving(edit, in: ["One", "Three"]) == ["One", "Three", "Two, changed"])
        #expect(WorkspaceContextFacts.removing("Two", at: 1, from: ["Two", "Three"]) == ["Three"])
        #expect(WorkspaceContextFacts.removing("Two", at: 1, from: ["One", "Three"]) == ["One", "Three"])
        // The same words twice: the one that was opened.
        #expect(WorkspaceContextFacts.removing("A", at: 2, from: ["A", "B", "A"]) == ["A", "B"])
    }

    // MARK: Length

    @Test("The length shows only near the limit")
    func lengthNotice() {
        let limit = WorkspaceContextLength.limit
        #expect(WorkspaceContextLength.notice(for: String(repeating: "a", count: 55_000)) == nil)
        #expect(WorkspaceContextLength.notice(for: String(repeating: "a", count: limit)) == .near(count: limit))
        #expect(WorkspaceContextLength.notice(for: String(repeating: "a", count: limit + 7)) == .over(by: 7))
        // Characters, not bytes, and not the empty lines that a save drops.
        #expect(WorkspaceContextLength.notice(for: String(repeating: "é", count: limit / 2)) == nil)
        #expect(WorkspaceContextLength.notice(for: String(repeating: "a", count: limit) + "\n\n") == .near(count: limit))
    }

    @Test("The limit is the one where a prompt starts to cut the instructions", arguments: [0, 1])
    func limitMatchesThePrompt(extra: Int) throws {
        let context = try Self.makeContext()
        let workspace = Workspace(name: "Example", primaryPath: "/tmp/workspace-context/limit")
        workspace.instructions = String(repeating: "a", count: WorkspaceContextLength.limit + extra)
        context.insert(workspace)
        let task = AgentTask(title: "Example", goal: "Example", workspace: workspace)
        context.insert(task)

        let manifest = AgentPromptBuilder.buildPromptAssembly(for: task)
        let section = try #require(manifest.sections.first { $0.kind == .workspaceInstructions })
        #expect(section.isTruncated == (extra > 0))
    }
}
