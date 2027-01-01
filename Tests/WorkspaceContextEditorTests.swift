import AppKit
import SwiftData
import SwiftUI
import Testing
import ASTRAModels
import ASTRAPersistence
@testable import ASTRA

/// The real page in a window that is never shown. What Save writes is the
/// draft, so the tests compare it with the text on screen.
@Suite("Workspace context page", .serialized)
@MainActor
struct WorkspaceContextEditorTests {
    private static let sample = """
    First line

    ## Before **you** start
    - Read the **request** now.
    - Second `code` item.

    Last line
    """

    // MARK: Marks

    @Test("Only the line with the cursor shows its marks, and the text never changes")
    func marksFollowTheCursor() async throws {
        let page = try await PageFixture(Self.sample)
        defer { page.close() }

        await page.moveCursor(to: "First line")
        #expect(page.isHidden("## Before"))
        #expect(page.isHidden("**request"))
        #expect(page.isHidden("`code"))

        await page.moveCursor(to: "request")
        #expect(!page.isHidden("**request"))
        #expect(page.isHidden("## Before"))

        await page.moveCursor(to: "you")
        #expect(!page.isHidden("## Before"))
        #expect(!page.isHidden("**you"))
        #expect(page.isHidden("**request"))

        #expect(page.textView.string == Self.sample)
        #expect(page.draft.text == Self.sample)
        #expect(!page.undoManager.canUndo, "a mark that is shown or hidden is no edit")
        #expect(!page.draft.hasUnsavedChanges)
    }

    @Test("Without the keyboard, the page shows no marks at all")
    func marksHiddenWhileReading() async throws {
        let page = try await PageFixture(Self.sample)
        defer { page.close() }
        await page.moveCursor(to: "request")
        #expect(!page.isHidden("**request"))
        page.window.makeFirstResponder(nil)
        await page.settle()
        #expect(page.isHidden("**request"))
    }

    @Test("A copy has the exact Markdown, with the hidden marks")
    func copy() async throws {
        let page = try await PageFixture(Self.sample)
        defer { page.close() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        page.textView.setSelectedRange(NSRange(location: 0, length: (Self.sample as NSString).length))
        await page.settle()
        #expect(page.textView.writeSelection(to: pasteboard, types: page.textView.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == Self.sample)
    }

    @Test("VoiceOver gets a name for the text and the text itself")
    func accessibility() async throws {
        let page = try await PageFixture(Self.sample)
        defer { page.close() }
        #expect(page.textView.accessibilityLabel() == "Workspace instructions")
        #expect(page.textView.accessibilityValue() == Self.sample)
    }

    @Test("Headings, bold and code get their own face, and a word with underscores does not")
    func styles() async throws {
        let page = try await PageFixture("# Title\nPlain file_name_v2 **bold** `code`\n```\nblock\n```\n| a | b |")
        defer { page.close() }
        let plain = try page.font(of: "Plain")
        #expect(try page.font(of: "Title").pointSize > plain.pointSize)
        #expect(try page.font(of: "file_name_v2") == plain)
        #expect(page.attribute(.obliqueness, of: "name") == nil)
        #expect(try page.font(of: "bold") != plain)
        #expect(!hasOneWidth(plain))
        for code in ["code", "block", "| a"] {
            #expect(hasOneWidth(try page.font(of: code)), "\(code)")
        }
    }

    /// Measured, because the Roboto Mono in the app does not declare that it is
    /// fixed: `isFixedPitch` was false for it on macOS 26 and is true on 27.
    private func hasOneWidth(_ font: NSFont) -> Bool {
        let widths = ["i", "W", "."].map { ($0 as NSString).size(withAttributes: [.font: font]).width }
        return widths.allSatisfy { abs($0 - widths[0]) < 0.01 }
    }

    // MARK: Undo

    @Test("Undo and redo reach the draft, and the look follows")
    func undoAndRedo() async throws {
        let page = try await PageFixture(Self.sample)
        defer { page.close() }

        await page.moveCursor(to: "First line")
        await page.type("# ")
        await page.moveCursor(to: "Last line")
        await page.type("**x** ")
        let edited = page.textView.string
        #expect(edited.hasPrefix("# First line") && edited.hasSuffix("**x** Last line"))
        #expect(page.draft.text == edited)

        await page.perform("undo:", while: { page.undoManager.canUndo })
        #expect(page.textView.string == Self.sample && page.draft.text == Self.sample)
        #expect(!page.draft.hasUnsavedChanges)
        #expect(page.looksLikeNew())

        await page.perform("redo:", while: { page.undoManager.canRedo })
        #expect(page.textView.string == edited && page.draft.text == edited)
        #expect(page.looksLikeNew())
    }

    @Test("A toolbar action reaches the draft and can be undone")
    func toolbarAction() async throws {
        let page = try await PageFixture("one two")
        defer { page.close() }
        page.textView.setSelectedRange(NSRange(location: 0, length: 3))
        page.editor.formatting.toggleBold()
        await page.settle()
        #expect(page.draft.text == "**one** two")
        await page.perform("undo:", while: { page.undoManager.canUndo })
        #expect(page.draft.text == "one two")
    }

    @Test("Undo still works after a save, and after a cancel it cannot touch the saved text")
    func undoAroundSaveAndCancel() async throws {
        let page = try await PageFixture("Saved")
        defer { page.close() }
        await page.moveCursor(to: "Saved")
        await page.type("Not ")
        try await page.pressCommandS()
        #expect(page.workspace.instructions == "Not Saved" && page.commits == 1)
        #expect(!page.draft.hasUnsavedChanges)

        await page.perform("undo:", while: { page.undoManager.canUndo })
        #expect(page.draft.text == "Saved" && page.draft.hasUnsavedChanges)
        #expect(page.workspace.instructions == "Not Saved")

        page.draft.cancel()
        await page.settle()
        #expect(page.textView.string == "Not Saved" && !page.draft.hasUnsavedChanges)
        #expect(!page.undoManager.canUndo, "an old step would cut characters out of another text")
    }

    // MARK: Typing

    @Test("Letters an input method is still composing are not styled and not in the draft")
    func composing() async throws {
        let page = try await PageFixture(Self.sample)
        defer { page.close() }
        await page.moveCursor(to: "First line")
        let styled = page.highlighter.styledCharacterCount
        for letter in ["k", "か"] {
            page.textView.setMarkedText(
                letter, selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            await page.settle()
        }
        #expect(page.textView.hasMarkedText())
        #expect(page.highlighter.styledCharacterCount == styled)
        #expect(page.draft.text == Self.sample)

        await page.type("家")
        #expect(!page.textView.hasMarkedText())
        #expect(page.draft.text == "家" + Self.sample)
    }

    @Test("Save keeps what an input method is still composing")
    func saveWhileComposing() async throws {
        let page = try await PageFixture("Saved")
        defer { page.close() }
        await page.moveCursor(to: "Saved")
        await page.type("x")
        page.textView.setMarkedText(
            "´", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        try await page.pressCommandS()
        #expect(page.workspace.instructions == "x´Saved")
        #expect(page.textView.string == "x´Saved")
    }

    @Test("Escape puts the cursor away and keeps the text")
    func escape() async throws {
        let page = try await PageFixture("Saved")
        defer { page.close() }
        await page.moveCursor(to: "Saved")
        await page.type("Not ")
        page.textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await page.settle()
        #expect(!page.hasKeyboard)
        #expect(page.draft.text == "Not Saved" && page.draft.hasUnsavedChanges)
    }

    @Test("Under a shelf that has the whole window, the page takes no keys")
    func covered() async throws {
        let page = try await PageFixture("Some text", facts: ["One"])
        defer { page.close() }
        page.draft.openFact(WorkspaceContextFactEdit(opening: "One", at: 0))
        await page.settle()
        func takesKeys() -> [Bool] {
            func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
            return views(in: page.window.contentView!)
                .filter { $0 is NSTextView || ($0 as? NSTextField)?.isEditable == true }.map(\.acceptsFirstResponder)
        }
        #expect(page.textView.acceptsFirstResponder && takesKeys().contains(true))
        page.window.makeFirstResponder(page.textView)

        await page.cover(true)
        #expect(!page.textView.acceptsFirstResponder && !page.hasKeyboard)
        #expect(!takesKeys().contains(true))

        await page.cover(false)
        #expect(page.textView.acceptsFirstResponder)
        #expect(page.textView.string == "Some text" && page.draft.fact?.text == "One")
    }

    @Test("Another change on the page leaves the text and its history alone")
    func pageUpdateWhileTyping() async throws {
        let page = try await PageFixture("Text", facts: ["One"])
        defer { page.close() }
        await page.moveCursor(to: "Text")
        await page.type("My ")
        page.workspace.memories.append("Two")
        await page.settle()
        #expect(page.textView.string == "My Text" && page.draft.text == "My Text")
        #expect(page.textView.selectedRange() == NSRange(location: 3, length: 0))
        #expect(page.undoManager.canUndo)
    }

    @Test("An empty page has the cursor ready, a written one waits to be read")
    func initialFocus() async throws {
        let empty = try await PageFixture("", takesKeyboard: false)
        defer { empty.close() }
        #expect(empty.hasKeyboard)
        let written = try await PageFixture("Text", takesKeyboard: false)
        defer { written.close() }
        #expect(!written.hasKeyboard)
    }

    @Test("The line with the cursor stays in view while the text grows past the page")
    func cursorStaysVisible() async throws {
        let page = try await PageFixture("Start", facts: ["One"])
        defer { page.close() }
        page.textView.setSelectedRange(NSRange(location: 5, length: 0))
        for index in 0..<30 {
            await page.type("\n")
            #expect(page.isCursorVisible, "after line break \(index)")
            await page.type("Line \(index)")
        }
        #expect(page.isCursorVisible)
        #expect(page.clip.bounds.minY > 0)
    }

    // MARK: A long text

    /// More than 55,000 characters, with a code block and a table now and then.
    private static let longText: String = {
        var text = "# Example\n\nEvery delivery goes to a partner.\n\n"
        var section = 0
        while text.utf16.count < 55_000 {
            section += 1
            text += "## Section \(section)\n- Read the **request** and `reply_\(section).md`.\n"
            text += "1. Count the rows in each table, and list every change above 5%. A longer line that wraps.\n\n"
            if section.isMultiple(of: 9) {
                text += "```swift\n# not a heading\nlet a = 1\n```\n\n| a | b |\n| 1 | 2 |\n\n> A quote.\n\n"
            }
        }
        return text
    }()

    @Test("In 55,000 characters, a key styles its own line and nothing else")
    func styledCharactersPerKey() async throws {
        let page = try await PageFixture(Self.longText)
        defer { page.close() }
        let places = ["delivery", "Section 7\n", "**request", "Count the rows", "Section 200\n", "let a = 1", "1 | 2 |", "A quote"]

        for place in places {
            await page.moveCursor(to: place)
            for _ in 0..<5 {
                let before = page.highlighter.styledCharacterCount
                page.textView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
                let current = page.textView.string as NSString
                let line = current.lineRange(for: page.textView.selectedRange())
                #expect(page.highlighter.styledCharacterCount - before == line.length, "in \(place)")
                #expect(page.draft.text == page.textView.string)
            }
        }
        await page.settle()
        #expect(page.looksLikeNew())
    }

    @Test("Moving the cursor styles the line it left and the line it is on")
    func styledCharactersPerMove() async throws {
        let page = try await PageFixture(Self.longText)
        defer { page.close() }
        await page.moveCursor(to: "## Section 7\n")
        let before = page.highlighter.styledCharacterCount
        await page.moveCursor(to: "## Section 200\n")
        #expect(page.highlighter.styledCharacterCount - before == "## Section 7\n## Section 200\n".utf16.count)
        #expect(page.textView.string == Self.longText)
    }

    @Test("A code fence that opens styles its own line in the key, and the rest after it")
    func openingAFence() async throws {
        let page = try await PageFixture(Self.longText)
        defer { page.close() }
        let blankLine = (Self.longText as NSString).range(of: "\n\nEvery").location + 1
        page.textView.setSelectedRange(NSRange(location: blankLine, length: 0))
        await page.settle()
        page.insertWithoutWaiting("``")

        let before = page.highlighter.styledCharacterCount
        page.insertWithoutWaiting("`")
        #expect(page.highlighter.styledCharacterCount - before <= 4)
        #expect(page.highlighter.hasUnsettledFences)
        await page.settle(until: { !page.highlighter.hasUnsettledFences })
        #expect(page.looksLikeNew())

        page.textView.deleteBackward(nil)
        await page.settle(until: { !page.highlighter.hasPendingEdit && !page.highlighter.hasUnsettledFences })
        #expect(page.looksLikeNew())
        #expect(page.draft.text == page.textView.string)
    }

    // MARK: Drafts

    @Test("The draft is still there after the page or its window closes")
    func draftSurvivesThePage() async throws {
        let drafts = WorkspaceContextDraftStore()
        let first = try await PageFixture("Saved", drafts: drafts)
        await first.moveCursor(to: "Saved")
        await first.type("Not ")
        first.close()
        await first.settle()
        #expect(first.textView.delegate == nil, "the page should have let go of its text view")
        #expect(drafts.hasUnsavedChanges(in: first.workspace.id))

        let second = try await PageFixture(first.workspace, drafts: drafts)
        defer { second.close() }
        #expect(second.textView.string == "Not Saved")
        #expect(second.workspace.instructions == "Saved" && first.commits == 0)
    }

    @Test("A text that changed elsewhere is shown when there is no draft, and waits when there is one")
    func outsideChange() async throws {
        let page = try await PageFixture("Saved")
        defer { page.close() }
        page.workspace.instructions = "Changed elsewhere"
        await page.settle()
        #expect(page.textView.string == "Changed elsewhere")

        await page.moveCursor(to: "Changed")
        await page.type("Mine: ")
        page.workspace.instructions = "Changed again"
        await page.settle()
        #expect(page.textView.string == "Mine: Changed elsewhere")
        #expect(page.draft.conflictingText == "Changed again")
        #expect(page.workspace.instructions == "Changed again")

        page.draft.useSavedText()
        await page.settle()
        #expect(page.textView.string == "Changed again" && !page.draft.hasUnsavedChanges)
        #expect(page.looksLikeNew())
    }

    /// Reading the facts of a deleted workspace traps, so without the check
    /// this test ends the process.
    @Test("A workspace deleted while its page is open leaves an empty page")
    func deletedWorkspace() async throws {
        let page = try await PageFixture(Self.sample, facts: ["Reports are written in Markdown."])
        defer { page.close() }
        let context = try #require(page.workspace.modelContext)
        let draft = page.draft
        try context.save()

        context.delete(page.workspace)
        try context.save()
        draft.edit("")
        await page.settle()

        #expect(!page.workspace.isLive)
        #expect(page.textView.window == nil)
        #expect(page.commits == 0)
    }

    @Test("Two windows show the same draft")
    func twoWindows() async throws {
        let drafts = WorkspaceContextDraftStore()
        let one = try await PageFixture("Text", drafts: drafts)
        defer { one.close() }
        let other = try await PageFixture(one.workspace, drafts: drafts)
        defer { other.close() }
        await one.moveCursor(to: "Text")
        await one.type("My **own** ")
        #expect(other.textView.string == "My **own** Text")
        #expect(other.looksLikeNew())
    }

    // MARK: Outline

    @Test("The outline scrolls to a heading and to the facts, and follows the scrolling")
    func outline() async throws {
        let page = try await PageFixture(Self.longText, facts: ["One", "Two"])
        defer { page.close() }
        let outline = page.editor.outline
        #expect(outline.items.first?.title == "Example")
        #expect(!outline.items.contains { $0.title == "not a heading" })
        #expect(outline.current == .instructions)

        page.editor.go(to: .heading(5))
        await page.settle()
        #expect(outline.current == .heading(5))
        #expect(page.isVisible(character: outline.locations[5]))
        #expect(!page.draft.hasUnsavedChanges)

        page.editor.go(to: .facts)
        await page.settle()
        #expect(outline.current == .facts)

        let line = page.rect(ofCharacter: outline.locations[20])
        await page.scroll(to: line.minY)
        #expect(outline.current == .heading(20))
        await page.scroll(to: 0)
        #expect(outline.current == .instructions)
    }

    @Test("A heading that is typed appears in the outline")
    func outlineFollowsTyping() async throws {
        let page = try await PageFixture("# One\ntwo")
        defer { page.close() }
        #expect(page.editor.outline.items.map(\.title) == ["One"])
        await page.moveCursor(to: "two")
        await page.type("## ")
        await page.settle(until: { page.editor.outline.items.count == 2 })
        #expect(page.editor.outline.items.map(\.title) == ["One", "two"])
    }

    @Test("The outline needs a wide page and more than one heading")
    func outlineVisibility() {
        #expect(WorkspaceContextPageLayout.showsOutline(pageWidth: 900, headingCount: 2))
        #expect(!WorkspaceContextPageLayout.showsOutline(pageWidth: 899, headingCount: 2))
        #expect(!WorkspaceContextPageLayout.showsOutline(pageWidth: 1_400, headingCount: 1))
    }

    @Test("The text takes the width the outline leaves, and every line has room", arguments: [640, 1_200])
    func widths(width: CGFloat) async throws {
        let page = try await PageFixture(Self.longText, width: width)
        defer { page.close() }
        let layoutManager = try #require(page.textView.layoutManager)
        let container = try #require(page.textView.textContainer)
        #expect(abs(container.size.width - page.textView.bounds.width) < 1)
        #expect(page.textView.bounds.height >= layoutManager.usedRect(for: container).height)
        let left = page.textView.convert(NSPoint.zero, to: nil).x
        #expect((left > WorkspaceContextPageLayout.outlineWidth) == (width > 900))
        #expect(left + page.textView.bounds.width <= width)
    }
}

@MainActor
private final class PageFixture: CustomReflectable {
    /// Retained for the process: a released container traps a later suite.
    private static var retained: [ModelContainer] = []

    let workspace: Workspace
    let drafts: WorkspaceContextDraftStore
    let window: NSWindow
    let textView: WorkspaceContextTextView
    let editor: WorkspaceContextEditor
    private(set) var commits = 0
    private let host: NSHostingView<AnyView>
    private let page: (_ isCovered: Bool) -> AnyView

    var draft: WorkspaceContextDraft { drafts.draft(for: workspace) }
    var undoManager: UndoManager { editor.undoManager }
    var highlighter: WorkspaceContextHighlighter { editor.highlighter! }
    var hasKeyboard: Bool { window.firstResponder === textView }
    var clip: NSClipView { textView.enclosingScrollView!.contentView }

    convenience init(
        _ text: String,
        facts: [String] = [],
        drafts: WorkspaceContextDraftStore? = nil,
        width: CGFloat = 1_200,
        takesKeyboard: Bool = true
    ) async throws {
        let container = try ModelContainer(
            for: ASTRASchema.current,
            migrationPlan: ASTRAMigrationPlan.self,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        Self.retained.append(container)
        let workspace = Workspace(name: "Example", primaryPath: "/tmp/workspace-context/page")
        workspace.instructions = text
        workspace.memories = facts
        container.mainContext.insert(workspace)
        try await self.init(
            workspace, drafts: drafts ?? WorkspaceContextDraftStore(), width: width, takesKeyboard: takesKeyboard
        )
    }

    init(
        _ workspace: Workspace,
        drafts: WorkspaceContextDraftStore,
        width: CGFloat = 1_200,
        takesKeyboard: Bool = true
    ) async throws {
        self.workspace = workspace
        self.drafts = drafts
        let counter = CommitCounter()
        let size = CGSize(width: width, height: 700)
        func page(isCovered: Bool) -> AnyView {
            AnyView(
                WorkspaceContextPage(workspace: workspace, drafts: drafts, commit: { _ in counter.count?() })
                    .environment(\.isCoveredByShelf, isCovered)
                    .frame(width: size.width, height: size.height)
            )
        }
        self.page = page
        let host = NSHostingView(rootView: page(isCovered: false))
        self.host = host
        // Off every display, and never ordered in.
        window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        textView = try #require(Self.first(WorkspaceContextTextView.self, in: host))
        editor = try #require(textView.editor)
        counter.count = { [weak self] in self?.commits += 1 }
        await settle()
        if takesKeyboard {
            window.makeFirstResponder(textView)
            await settle()
        }
    }

    private final class CommitCounter {
        var count: (() -> Void)?
    }

    /// As a shelf that takes the whole window does.
    func cover(_ isCovered: Bool) async {
        host.rootView = page(isCovered)
        await settle()
    }

    /// Takes the page away as another page would, and then its window.
    func close() {
        host.rootView = AnyView(EmptyView())
        spin()
        window.contentView = nil
        window.close()
    }

    /// Lets SwiftUI apply its updates and ends the current undo group.
    func settle() async {
        for _ in 0..<3 { await turn() }
    }

    /// Counts turns of the run loop and not seconds.
    func settle(until done: () -> Bool) async {
        for _ in 0..<400 where !done() { await turn() }
        await settle()
    }

    /// The page puts some work off with `DispatchQueue.main.async`. A test is a
    /// job of the main queue itself, so that work waits until the test suspends,
    /// however long it runs the run loop.
    private func turn() async {
        spin()
        await Task.yield()
    }

    private func spin() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        host.layoutSubtreeIfNeeded()
    }

    /// A failed expectation prints everything a value holds, and a page holds
    /// its whole text many times: one failure was 80,000 lines.
    nonisolated var customMirror: Mirror { Mirror(PageFixture.self, children: [:]) }

    // MARK: Editing

    /// Puts the cursor before the first appearance of `text`.
    func moveCursor(to text: String) async {
        textView.setSelectedRange(NSRange(location: location(of: text), length: 0))
        await settle()
    }

    func type(_ characters: String) async {
        insertWithoutWaiting(characters)
        await settle()
    }

    /// One character at a time, as the keyboard does.
    func insertWithoutWaiting(_ characters: String) {
        for character in characters {
            textView.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    /// Goes through the responder chain, as the Edit menu does, and checks the
    /// draft after every step.
    func perform(_ action: String, while condition: () -> Bool) async {
        var steps = 0
        while condition(), steps < 40 {
            #expect(textView.tryToPerform(Selector((action)), with: nil))
            await settle()
            #expect(draft.text == textView.string, "step \(steps) of \(action)")
            steps += 1
        }
        #expect(steps > 0, "there was nothing to \(action)")
    }

    func pressCommandS() async throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "s",
            charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1
        ))
        #expect(window.performKeyEquivalent(with: event))
        await settle()
    }

    // MARK: Looks

    private func location(of text: String) -> Int {
        (textView.string as NSString).range(of: text).location
    }

    /// Whether the first character of `text` takes no space.
    func isHidden(_ text: String) -> Bool {
        let layoutManager = textView.layoutManager!
        let glyph = layoutManager.glyphIndexForCharacter(at: location(of: text))
        return layoutManager.propertyForGlyph(at: glyph).contains(.null)
    }

    func attribute(_ key: NSAttributedString.Key, of text: String) -> Any? {
        textView.textStorage?.attribute(key, at: location(of: text), effectiveRange: nil)
    }

    func font(of text: String) throws -> NSFont {
        try #require(attribute(.font, of: text) as? NSFont)
    }

    /// Whether the edits left the same look as styling the whole text at once.
    func looksLikeNew() -> Bool {
        let whole = NSTextStorage(string: textView.string)
        let reference = WorkspaceContextHighlighter(storage: whole, style: highlighter.style)
        reference.styleAll(activeLines: highlighter.activeLines)
        return whole.isEqual(to: textView.textStorage!)
    }

    // MARK: Places

    func rect(ofCharacter character: Int) -> NSRect {
        let layoutManager = textView.layoutManager as! WorkspaceContextLayoutManager
        var rect = layoutManager.lineRect(forCharacterAt: character) ?? .zero
        rect.size.width = 10
        return textView.enclosingScrollView!.documentView!.convert(rect, from: textView)
    }

    func isVisible(character: Int) -> Bool {
        clip.bounds.insetBy(dx: 0, dy: -1).contains(rect(ofCharacter: character))
    }

    var isCursorVisible: Bool { isVisible(character: textView.selectedRange().location) }

    func scroll(to y: CGFloat) async {
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        textView.enclosingScrollView!.reflectScrolledClipView(clip)
        await settle()
    }

    private static func first<Found: NSView>(_ type: Found.Type, in view: NSView) -> Found? {
        if let found = view as? Found { return found }
        for subview in view.subviews {
            if let found = first(type, in: subview) { return found }
        }
        return nil
    }
}
