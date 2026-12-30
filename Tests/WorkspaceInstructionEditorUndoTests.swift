import AppKit
import Testing
@testable import ASTRA

/// Undo of what only the instructions editor does: its toolbar actions and its
/// Markdown styling. `TextEditorUndoTests` covers plain typing.
@Suite("Workspace instruction editor undo", .serialized)
@MainActor
struct WorkspaceInstructionEditorUndoTests {
    private let controller = WorkspaceInstructionEditorController()

    @Test("Undo and redo work after a toolbar action", arguments: ToolbarAction.allCases)
    func undoAfterToolbarAction(_ action: ToolbarAction) throws {
        let fixture = try makeFixture(text: "one\ntwo")
        defer { fixture.tearDown() }

        fixture.textView.setSelectedRange(NSRange(location: 0, length: 7))
        action.perform(on: controller)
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
        let fixture = try makeFixture(text: "Title")
        defer { fixture.tearDown() }
        let plainFont = try fixture.fontOfLastCharacter()

        controller.applyHeading(level: 1)
        fixture.settle()
        let headingFont = try fixture.fontOfLastCharacter()
        #expect(headingFont.pointSize > plainFont.pointSize)

        fixture.undoEverything()
        #expect(try fixture.fontOfLastCharacter() == plainFont)

        fixture.redoEverything()
        #expect(try fixture.fontOfLastCharacter() == headingFont)
    }

    private func makeFixture(text: String) throws -> TextEditorUndoFixture {
        try TextEditorUndoFixture(text: text) { text, _ in
            WorkspaceInstructionEditorView(text: text, controller: controller)
        }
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
