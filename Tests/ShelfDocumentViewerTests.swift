import AppKit
import SwiftUI
import Testing
@testable import ASTRA

/// The viewer that the Files shelf and the workspace pages share.
@Suite("Shelf document viewer")
@MainActor
struct ShelfDocumentViewerTests {
    private func shownTexts(
        _ document: ShelfMarkdownDocument, mode: ShelfTextViewMode, isEditing: Bool = false, pauses: Bool = false
    ) -> [NSTextView] {
        let host = NSHostingView(rootView: ShelfDocumentViewer(
            document: document, text: .constant(document.content), viewMode: .constant(mode),
            isEditing: .constant(isEditing), wrapLines: true, pausesLargePreview: pauses,
            actions: .init(retry: {}, openExternal: {}, revealInFinder: {}, allowLargePreview: {})
        ).frame(width: 600, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        func texts(in view: NSView) -> [NSTextView] {
            ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(texts(in:))
        }
        return texts(in: host)
    }

    @Test("Markdown shows rendered or raw, and only the editor can be typed in")
    func markdown() throws {
        let document = WorkspaceFilesFixture.document("/tmp/files-tests/a.md", content: "# Title\n\ntext", kind: .markdown)
        let preview = try #require(shownTexts(document, mode: .preview).first)
        #expect(preview.string.hasPrefix("Title"))
        #expect(!preview.isEditable)
        let source = try #require(shownTexts(document, mode: .source).first)
        #expect(source.string.hasPrefix("# Title"))
        #expect(!source.isEditable)
        #expect(try #require(shownTexts(document, mode: .source, isEditing: true).first).isEditable)
    }

    @Test("A kind without a rendered form shows its source in either mode")
    func plainText() throws {
        let document = WorkspaceFilesFixture.document("/tmp/files-tests/a.sql", content: "select 1")
        #expect(shownTexts(document, mode: .preview).first?.string == "select 1")
    }

    @Test("A covered editor gives up the keyboard and keeps its text and its undo")
    func coveredEditor() throws {
        var text = "before"
        func editor(isCovered: Bool) -> some View {
            ShelfTextEditorView(
                text: Binding(get: { text }, set: { text = $0 }), isEditable: true, wrapLines: true
            )
            .environment(\.isCoveredByShelf, isCovered)
            .frame(width: 400, height: 300)
        }
        let host = NSHostingView(rootView: editor(isCovered: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func find(in view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap(find(in:)).first
        }
        let textView = try #require(find(in: host))
        #expect(textView.acceptsFirstResponder)
        #expect(window.makeFirstResponder(textView))
        textView.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        #expect(text == "typed before")

        host.rootView = editor(isCovered: true)
        host.layoutSubtreeIfNeeded()
        #expect(!textView.acceptsFirstResponder)
        #expect(window.firstResponder !== textView)
        #expect(textView.string == "typed before")

        host.rootView = editor(isCovered: false)
        host.layoutSubtreeIfNeeded()
        #expect(textView.acceptsFirstResponder)
        #expect(window.makeFirstResponder(textView))
        #expect(textView.undoManager?.canUndo == true)
        textView.undoManager?.undo()
        #expect(text == "before")
    }

    @Test("A text that is only read does not take the keyboard while it is covered", arguments: [true, false])
    func coveredText(isMarkdown: Bool) throws {
        func page(isCovered: Bool) -> some View {
            Group {
                if isMarkdown {
                    SelectableMarkdownDocumentView(text: "Text", signature: "1")
                } else {
                    ShelfSyntaxHighlightedTextView(text: "Text", language: .sql, wrapLines: true, signature: "1")
                }
            }
            .environment(\.isCoveredByShelf, isCovered)
            .frame(width: 400, height: 300)
        }
        let host = NSHostingView(rootView: page(isCovered: false))
        func find(in view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap(find(in:)).first
        }
        host.layoutSubtreeIfNeeded()
        let textView = try #require(find(in: host))
        #expect(textView.acceptsFirstResponder)
        host.rootView = page(isCovered: true)
        host.layoutSubtreeIfNeeded()
        #expect(!textView.acceptsFirstResponder)
        host.rootView = page(isCovered: false)
        host.layoutSubtreeIfNeeded()
        #expect(textView.acceptsFirstResponder)
    }

    @Test("What cannot or should not be shown has no text on screen")
    func descriptions() {
        var document = WorkspaceFilesFixture.document("/tmp/files-tests/a.txt")
        #expect(shownTexts(document, mode: .source, pauses: true).isEmpty)
        document.errorMessage = "Could not read a.txt"
        #expect(shownTexts(document, mode: .source).isEmpty)
        #expect(shownTexts(WorkspaceFilesFixture.document("/tmp/files-tests/a.bin", kind: .unsupported), mode: .source).isEmpty)
    }

    @Test("A large text waits for the person, unless it has unsaved changes")
    func largeText() {
        var document = WorkspaceFilesFixture.document("/tmp/files-tests/a.txt")
        #expect(!document.pausesLargePreview(isAllowed: false))
        document.isLargePreview = true
        #expect(document.pausesLargePreview(isAllowed: false))
        #expect(!document.pausesLargePreview(isAllowed: true))
        document.content = "changed"
        #expect(!document.pausesLargePreview(isAllowed: false))
    }

    @Test("Lines and sizes in words")
    func facts() {
        #expect(ShelfDocumentFacts.lineCount("") == 0)
        #expect(ShelfDocumentFacts.lineCount("a\n\nb") == 3)
        #expect(ShelfDocumentFacts.sizeLabel(0).isEmpty)
        #expect(!ShelfDocumentFacts.sizeLabel(2_000).isEmpty)
        #expect(ShelfDocumentFacts.imageSizeLabel(CGSize(width: 640, height: 480)) == "640 x 480")
        #expect(ShelfTextDocumentKind.allKindsForTests.filter(\.hasPreviewAndSource) == [.markdown, .json])
    }
}

private extension ShelfTextDocumentKind {
    static let allKindsForTests: [ShelfTextDocumentKind] = [.markdown, .json, .image, .text, .unsupported]
}
