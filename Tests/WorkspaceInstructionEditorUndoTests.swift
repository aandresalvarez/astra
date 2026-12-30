import AppKit
import Observation
import SwiftUI
import Testing
@testable import ASTRA

/// Hosts the real editor in a window and undoes the way the Edit menu does:
/// through the responder chain. What Save writes is the binding, so every step
/// compares it with the text on screen.
@Suite("Workspace instruction editor undo", .serialized)
@MainActor
struct WorkspaceInstructionEditorUndoTests {
    @Test("Undo and redo reach the text that Save writes")
    func undoAndRedoReachTheBinding() throws {
        let fixture = try EditorFixture(text: "Hello")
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

    @Test("The next SwiftUI update does not bring undone text back")
    func updateAfterUndoKeepsTheUndoneText() throws {
        let fixture = try EditorFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.undoEverything()
        fixture.model.revision += 1
        fixture.settle()

        #expect(fixture.textView.string == "Hello")
        #expect(fixture.model.text == "Hello")
        #expect(fixture.undoManager.canRedo, "an unrelated update must not drop the redo history")
    }

    @Test("Typing after an undo continues from the undone text")
    func typingAfterUndo() throws {
        let fixture = try EditorFixture(text: "Hello")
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

    @Test("Undo and redo work after a toolbar action", arguments: ToolbarAction.allCases)
    func undoAfterToolbarAction(_ action: ToolbarAction) throws {
        let fixture = try EditorFixture(text: "one\ntwo")
        defer { fixture.tearDown() }

        fixture.textView.setSelectedRange(NSRange(location: 0, length: 7))
        action.perform(on: fixture.controller)
        fixture.settle()
        #expect(fixture.model.text == action.expectedText)

        fixture.undoEverything()
        #expect(fixture.textView.string == "one\ntwo")
        #expect(fixture.model.text == "one\ntwo")

        fixture.redoEverything()
        #expect(fixture.textView.string == action.expectedText)
        #expect(fixture.model.text == action.expectedText)
    }

    @Test("Markdown styling follows the text through undo and redo")
    func highlightingFollowsUndoAndRedo() throws {
        let fixture = try EditorFixture(text: "Title")
        defer { fixture.tearDown() }
        let plainFont = try fixture.fontOfLastCharacter()

        fixture.controller.applyHeading(level: 1)
        fixture.settle()
        let headingFont = try fixture.fontOfLastCharacter()
        #expect(headingFont.pointSize > plainFont.pointSize)

        fixture.undoEverything()
        #expect(try fixture.fontOfLastCharacter() == plainFont)

        fixture.redoEverything()
        #expect(try fixture.fontOfLastCharacter() == headingFont)
    }

    @Test("Replacing the text from outside drops the undo history")
    func externalChangeDropsUndoHistory() throws {
        let fixture = try EditorFixture(text: "Hello")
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

    @Test("The editor leaves no undo steps behind in its window")
    func windowUndoHistoryStaysClean() throws {
        let fixture = try EditorFixture(text: "Hello")
        defer { fixture.tearDown() }

        fixture.type("XY", at: 0)
        fixture.model.showsEditor = false
        fixture.settle()

        #expect(fixture.textView.delegate == nil, "the editor should have been dismantled")
        #expect(fixture.window.undoManager?.canUndo != true)
        #expect(fixture.model.text == "XYHello")
    }

    enum ToolbarAction: CaseIterable, Sendable {
        case bold, bulletList, numberedList

        var expectedText: String {
            switch self {
            case .bold: "**one\ntwo**"
            case .bulletList: "- one\n- two"
            case .numberedList: "1. one\n2. two"
            }
        }

        @MainActor
        func perform(on controller: WorkspaceInstructionEditorController) {
            switch self {
            case .bold: controller.toggleBold()
            case .bulletList: controller.toggleBulletList()
            case .numberedList: controller.toggleNumberedList()
            }
        }
    }
}

@MainActor
private final class EditorFixture {
    @Observable
    final class Model {
        var text: String
        var revision = 0
        var showsEditor = true

        init(text: String) {
            self.text = text
        }
    }

    private struct Host: View {
        let model: Model
        let controller: WorkspaceInstructionEditorController

        var body: some View {
            VStack {
                Text("Revision \(model.revision)")
                if model.showsEditor {
                    WorkspaceInstructionEditorView(
                        text: Binding(get: { model.text }, set: { model.text = $0 }),
                        controller: controller
                    )
                }
            }
            .frame(width: 320, height: 240)
        }
    }

    let model: Model
    let controller = WorkspaceInstructionEditorController()
    let window: NSWindow
    let textView: NSTextView
    let undoManager: UndoManager
    private let host: NSView

    init(text: String) throws {
        model = Model(text: text)
        window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Host(model: model, controller: controller))
        self.host = host
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        textView = try #require(controller.textView)
        window.makeFirstResponder(textView)
        undoManager = try #require(textView.undoManager)
        settle()
    }

    /// Types one character at a time, as the keyboard does.
    func type(_ characters: String, at location: Int) {
        textView.setSelectedRange(NSRange(location: location, length: 0))
        for character in characters {
            textView.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        settle()
    }

    /// How many steps AppKit makes of some typing is its own choice, so these
    /// go to the end of the history and check every step on the way.
    func undoEverything() {
        repeatWhile({ undoManager.canUndo }, action: "undo:")
    }

    func redoEverything() {
        repeatWhile({ undoManager.canRedo }, action: "redo:")
    }

    private func repeatWhile(_ condition: () -> Bool, action: String) {
        var steps = 0
        while condition(), steps < 20 {
            perform(action)
            #expect(model.text == textView.string, "step \(steps) of \(action)")
            steps += 1
        }
        #expect(steps > 0, "there was nothing to \(action)")
    }

    func perform(_ action: String) {
        #expect(window.firstResponder === textView)
        #expect(textView.tryToPerform(Selector((action)), with: nil))
        settle()
    }

    func fontOfLastCharacter() throws -> NSFont {
        let storage = try #require(textView.textStorage)
        return try #require(storage.attribute(.font, at: storage.length - 1, effectiveRange: nil) as? NSFont)
    }

    /// Ends the current undo group and lets SwiftUI apply pending updates.
    func settle() {
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }
    }

    func tearDown() {
        window.contentView = nil
        window.close()
    }
}
