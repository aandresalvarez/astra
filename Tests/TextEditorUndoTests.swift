import AppKit
import SwiftUI
import Testing
@testable import ASTRA

/// Undo and redo in every plain-text editor that edits through a binding: the
/// workspace instructions, the query in the Query shelf, the file in the Files
/// shelf, and what tasks should know of a new capability.
@Suite("Text editor undo", .serialized)
@MainActor
struct TextEditorUndoTests {
    @Test("Undo and redo reach the text that is saved or run", arguments: Editor.allCases)
    func undoAndRedoReachTheBinding(_ editor: Editor) throws {
        let fixture = try editor.makeFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        #expect(fixture.model.text == "XYHello")

        fixture.undoEverything()
        #expect(fixture.textView.string == "Hello")
        #expect(fixture.model.text == "Hello")

        fixture.redoEverything()
        #expect(fixture.textView.string == "XYHello")
        #expect(fixture.model.text == "XYHello")
    }

    @Test("The next SwiftUI update does not bring undone text back", arguments: Editor.allCases)
    func updateAfterUndoKeepsTheUndoneText(_ editor: Editor) throws {
        let fixture = try editor.makeFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.undoEverything()
        fixture.model.revision += 1
        fixture.settle()

        #expect(fixture.textView.string == "Hello")
        #expect(fixture.model.text == "Hello")
        #expect(fixture.undoManager.canRedo, "an unrelated update must not drop the redo history")
    }

    @Test("Typing after an undo continues from the undone text", arguments: Editor.allCases)
    func typingAfterUndo(_ editor: Editor) throws {
        let fixture = try editor.makeFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.undoEverything()
        fixture.type("Z", at: 5)

        #expect(fixture.textView.string == "HelloZ")
        #expect(fixture.model.text == "HelloZ")

        fixture.undoEverything()
        #expect(fixture.textView.string == "Hello")
        #expect(fixture.model.text == "Hello")
    }

    @Test("Replacing the text from outside drops the undo history", arguments: Editor.allCases)
    func externalChangeDropsUndoHistory(_ editor: Editor) throws {
        let fixture = try editor.makeFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.model.text = "abc"
        fixture.settle()
        #expect(fixture.textView.string == "abc")
        #expect(!fixture.undoManager.canUndo, "an old undo step would cut characters out of the new text")

        fixture.perform("undo:")
        #expect(fixture.textView.string == "abc")
        #expect(fixture.model.text == "abc")
    }

    @Test("The editor leaves no undo steps behind in its window", arguments: Editor.allCases)
    func windowUndoHistoryStaysClean(_ editor: Editor) throws {
        let fixture = try editor.makeFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.model.showsEditor = false
        fixture.settle()

        #expect(fixture.textView.delegate == nil, "the editor should have been dismantled")
        #expect(fixture.window.undoManager?.canUndo != true)
        #expect(fixture.model.text == "XYHello")
    }

    @Test("A file that becomes read-only drops its undo history")
    func readOnlyFileDropsUndoHistory() throws {
        let fixture = try Editor.shelfFile.makeFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.model.isEditable = false
        fixture.settle()
        #expect(!fixture.textView.isEditable)
        #expect(!fixture.undoManager.canUndo)

        fixture.model.isEditable = true
        fixture.settle()
        fixture.window.makeFirstResponder(fixture.textView)
        fixture.perform("undo:")
        #expect(fixture.textView.string == "XYHello")
        #expect(fixture.model.text == "XYHello")
    }

    @Test("A first draft arrives as one step, so undo takes it away and redo brings it back")
    func firstDraftIsOneStep() throws {
        let draft = "Count the files of each partner.\nSay which one is missing."
        let fixture = try TextEditorUndoFixture(text: "") { text, _ in
            CapabilityNewTextEditor(label: "Text", prompt: "Write here", minimumLines: 3, text: text, firstDraft: draft)
        }
        defer { fixture.tearDown() }
        fixture.model.text = draft
        fixture.settle()
        #expect(fixture.textView.string == draft)

        fixture.perform("undo:")
        #expect(fixture.textView.string.isEmpty && fixture.model.text.isEmpty)
        fixture.perform("redo:")
        #expect(fixture.textView.string == draft && fixture.model.text == draft)
    }

    @Test("A first draft that was there before the page opened is no step of typing")
    func firstDraftFromBefore() throws {
        let draft = "Count the files of each partner."
        let fixture = try TextEditorUndoFixture(text: draft) { text, _ in
            CapabilityNewTextEditor(label: "Text", prompt: "Write here", minimumLines: 3, text: text, firstDraft: draft)
        }
        defer { fixture.tearDown() }
        #expect(fixture.textView.string == draft)
        #expect(!fixture.undoManager.canUndo)
    }

    @Test("SQL styling follows the text through undo and redo")
    func sqlHighlightingFollowsUndoAndRedo() throws {
        let fixture = try Editor.shelfQuery.makeFixture(text: "SELEC")
        defer { fixture.tearDown() }
        let plainFont = try fixture.fontOfLastCharacter()

        fixture.type("T", at: 5)
        let keywordFont = try fixture.fontOfLastCharacter()
        #expect(keywordFont != plainFont)

        fixture.undoEverything()
        #expect(try fixture.fontOfLastCharacter() == plainFont)

        fixture.redoEverything()
        #expect(try fixture.fontOfLastCharacter() == keywordFont)
    }

    enum Editor: CaseIterable, Sendable {
        case workspaceInstructions, shelfQuery, shelfFile, newCapability

        @MainActor
        func makeFixture(text: String) throws -> TextEditorUndoFixture {
            switch self {
            case .workspaceInstructions:
                try TextEditorUndoFixture(text: text) { text, _ in
                    WorkspaceInstructionEditorView(text: text, controller: nil)
                }
            case .shelfQuery:
                try TextEditorUndoFixture(text: text) { text, _ in
                    SQLQueryEditorView(text: text)
                }
            case .shelfFile:
                try TextEditorUndoFixture(text: text) { text, model in
                    ShelfTextEditorView(text: text, isEditable: model.isEditable, wrapLines: true)
                }
            case .newCapability:
                try TextEditorUndoFixture(text: text) { text, model in
                    CapabilityNewTextEditor(label: "Text", prompt: "Write here", minimumLines: 3, text: text)
                        .disabled(!model.isEditable)
                }
            }
        }
    }
}
