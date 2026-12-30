import AppKit
import Observation
import SwiftUI
import Testing

/// Hosts a real text editor in a window and undoes the way the Edit menu does:
/// through the responder chain. What gets saved or run is the binding, so every
/// step compares it with the text on screen.
@MainActor
final class TextEditorUndoFixture {
    @Observable
    final class Model {
        var text: String
        var revision = 0
        var showsEditor = true
        var isEditable = true

        init(text: String) {
            self.text = text
        }
    }

    private struct Host<Editor: View>: View {
        let model: Model
        let editor: (Binding<String>, Model) -> Editor

        var body: some View {
            VStack {
                Text("Revision \(model.revision)")
                if model.showsEditor {
                    editor(Binding(get: { model.text }, set: { model.text = $0 }), model)
                }
            }
            .frame(width: 320, height: 240)
        }
    }

    let model: Model
    let window: NSWindow
    let textView: NSTextView
    let undoManager: UndoManager
    private let host: NSView

    init<Editor: View>(text: String, editor: @escaping (Binding<String>, Model) -> Editor) throws {
        model = Model(text: text)
        window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Host(model: model, editor: editor))
        self.host = host
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        textView = try #require(Self.firstTextView(in: host))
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

    private static func firstTextView(in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView { return textView }
        return view.subviews.lazy.compactMap { firstTextView(in: $0) }.first
    }

    func tearDown() {
        window.contentView = nil
        window.close()
    }
}
