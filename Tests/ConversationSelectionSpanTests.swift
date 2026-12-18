import AppKit
import SwiftUI
import Testing
@testable import ASTRA

/// A selection that begins in one text of the conversation runs on through
/// the texts after it — other paragraphs, code, a table, the agent's next
/// message — and passes over what is not a text, such as the grey line that
/// stands for work. These pin which texts a drag covers, how much of each,
/// and what a copy writes. No test sends a mouse event: the drag is given as
/// the point it has reached.
@Suite("Conversation selection across texts")
@MainActor
struct ConversationSelectionSpanTests {
    private typealias Span = ConversationSelectionSpan

    // MARK: - Which texts a drag covers

    @Test("A drag downward covers the texts it has passed whole, and the one under the pointer up to it")
    func dragDownwardCoversWhatItPassed() {
        // Three texts in a column, with room between them for a grey line.
        let texts = [
            Span.Placement(frame: CGRect(x: 0, y: 0, width: 400, height: 40)),
            Span.Placement(frame: CGRect(x: 0, y: 70, width: 400, height: 20)),
            Span.Placement(frame: CGRect(x: 0, y: 120, width: 400, height: 60))
        ]

        let inLast = Span.cover(anchor: 0, pointer: CGPoint(x: 90, y: 150), placements: texts)
        #expect(inLast.reaches == [.none, .whole, .upToPointer])
        #expect(inLast.anchorSide == .after, "the anchor's own selection runs to its end")
        #expect(inLast.order == [0, 1, 2])

        // On the grey line between the first two: nothing after it is reached yet.
        let onGreyLine = Span.cover(anchor: 0, pointer: CGPoint(x: 90, y: 55), placements: texts)
        #expect(onGreyLine.reaches == [.none, .none, .none])
        #expect(onGreyLine.anchorSide == .after)

        // Past the grey line under the second text: that text is whole.
        let underSecond = Span.cover(anchor: 0, pointer: CGPoint(x: 90, y: 100), placements: texts)
        #expect(underSecond.reaches == [.none, .whole, .none])

        // Level with a text but far to one side is still in that text.
        let besideLast = Span.cover(anchor: 0, pointer: CGPoint(x: 900, y: 150), placements: texts)
        #expect(besideLast.reaches == [.none, .whole, .upToPointer])
    }

    @Test("A drag upward covers from the pointer to the end of the text under it")
    func dragUpwardCoversFromThePointer() {
        let texts = [
            Span.Placement(frame: CGRect(x: 0, y: 0, width: 400, height: 40)),
            Span.Placement(frame: CGRect(x: 0, y: 70, width: 400, height: 20)),
            Span.Placement(frame: CGRect(x: 0, y: 120, width: 400, height: 60))
        ]

        let cover = Span.cover(anchor: 2, pointer: CGPoint(x: 50, y: 10), placements: texts)

        #expect(cover.reaches == [.fromPointer, .whole, .none])
        #expect(cover.anchorSide == .before, "the anchor's own selection runs from its start")

        let inside = Span.cover(anchor: 2, pointer: CGPoint(x: 50, y: 130), placements: texts)
        #expect(inside.reaches == [.none, .none, .none])
        #expect(inside.anchorSide == .inside)
    }

    @Test("Texts are read in order whatever order they are given in")
    func orderDoesNotDependOnTheList() {
        let texts = [
            Span.Placement(frame: CGRect(x: 0, y: 120, width: 400, height: 60)),
            Span.Placement(frame: CGRect(x: 0, y: 0, width: 400, height: 40)),
            Span.Placement(frame: CGRect(x: 0, y: 70, width: 400, height: 20))
        ]

        let cover = Span.cover(anchor: 1, pointer: CGPoint(x: 10, y: 130), placements: texts)

        #expect(cover.order == [1, 2, 0])
        #expect(cover.reaches == [.upToPointer, .none, .whole])
    }

    @Test("A table is crossed row by row, a row as tall as its tallest cell")
    func tableIsCrossedRowByRow() {
        let table = UUID()
        func cell(_ row: Int, _ column: Int, height: CGFloat = 16) -> Span.Placement {
            Span.Placement(
                frame: CGRect(x: CGFloat(column) * 120, y: 100 + CGFloat(row) * 60, width: 100, height: height),
                cell: Span.Cell(table: table, row: row, column: column)
            )
        }
        let above = Span.Placement(frame: CGRect(x: 0, y: 0, width: 400, height: 40))
        // Row 1's first cell wraps onto three lines; the others are one line.
        let texts = [above, cell(0, 0), cell(0, 1), cell(0, 2), cell(1, 0, height: 48), cell(1, 1), cell(1, 2)]

        // From the paragraph above to the middle cell of the second row.
        let toMiddle = Span.cover(anchor: 0, pointer: CGPoint(x: 150, y: 165), placements: texts)
        #expect(toMiddle.reaches == [.none, .whole, .whole, .whole, .whole, .upToPointer, .none])

        // Level with the tall cell's last line, under the short middle cell's
        // text: still the same row, and the cell to the right is not reached.
        let lowInRow = Span.cover(anchor: 0, pointer: CGPoint(x: 150, y: 200), placements: texts)
        #expect(lowInRow.reaches == [.none, .whole, .whole, .whole, .whole, .upToPointer, .none])

        // In the gap between two cells of a row: the one before is whole.
        let betweenCells = Span.cover(anchor: 0, pointer: CGPoint(x: 110, y: 165), placements: texts)
        #expect(betweenCells.reaches == [.none, .whole, .whole, .whole, .whole, .none, .none])

        // From a cell to the cell before it in the same row.
        let backInRow = Span.cover(anchor: 6, pointer: CGPoint(x: 150, y: 165), placements: texts)
        #expect(backInRow.reaches == [.none, .none, .none, .none, .none, .fromPointer, .none])
        #expect(backInRow.anchorSide == .before)

        // From a cell to a cell in an earlier row.
        let upARow = Span.cover(anchor: 4, pointer: CGPoint(x: 150, y: 105), placements: texts)
        #expect(upARow.reaches == [.none, .none, .fromPointer, .whole, .none, .none, .none])
    }

    @Test("A copy puts a tab between the cells of a row, a line break between rows, a blank line elsewhere")
    func separatorsFollowTheLayout() {
        let table = UUID()
        let prose = Span.Placement(frame: .zero)
        func cell(_ row: Int, _ column: Int, in table: UUID = table) -> Span.Placement {
            Span.Placement(frame: .zero, cell: Span.Cell(table: table, row: row, column: column))
        }

        #expect(Span.separator(cell(0, 0), cell(0, 1)) == "\t")
        #expect(Span.separator(cell(0, 2), cell(1, 0)) == "\n")
        #expect(Span.separator(prose, cell(0, 0)) == "\n\n")
        #expect(Span.separator(cell(1, 2), prose) == "\n\n")
        #expect(Span.separator(prose, prose) == "\n\n")
        #expect(Span.separator(cell(1, 2), cell(0, 0, in: UUID())) == "\n\n", "another table is another block")
    }

    @Test("Two messages with the same text keep their tables apart")
    func sameTableInTwoMessagesIsTwoTables() {
        // The parse of a text is cached: both messages have the same block ids.
        let table = UUID()
        func cell(_ row: Int, _ column: Int, message: UUID, top: CGFloat) -> Span.Placement {
            Span.Placement(
                frame: CGRect(x: CGFloat(column) * 120, y: top + CGFloat(row) * 30, width: 100, height: 16),
                cell: Span.Cell(table: table, row: row, column: column, message: message)
            )
        }
        let first = UUID(), second = UUID()
        let above = Span.Placement(frame: CGRect(x: 0, y: 0, width: 400, height: 40))
        let texts = [
            above,
            cell(0, 0, message: first, top: 100), cell(0, 1, message: first, top: 100),
            cell(1, 0, message: first, top: 100), cell(1, 1, message: first, top: 100),
            cell(0, 0, message: second, top: 400), cell(0, 1, message: second, top: 400),
            cell(1, 0, message: second, top: 400), cell(1, 1, message: second, top: 400)
        ]

        // Into the first row of the first message's table: the second message's is below the pointer.
        let cover = Span.cover(anchor: 0, pointer: CGPoint(x: 150, y: 108), placements: texts)
        #expect(cover.reaches == [.none, .whole, .upToPointer, .none, .none, .none, .none, .none, .none])
        #expect(cover.order == Array(texts.indices))
        #expect(Span.separator(texts[4], texts[5]) == "\n\n", "the same table in another message is another block")
        #expect(Span.separator(texts[1], texts[2]) == "\t")
    }

    @Test("Past its text, the selection runs from where the drag began, not from the line the pointer is level with")
    func ownSelectionPastTheTextKeepsTheDragsBeginning() {
        typealias View = MarkdownProseTextView
        // Begun at 30 in a wrapped cell of 40; the pointer went on to a later text.
        #expect(View.rangePastText(from: NSRange(location: 30, length: 0), side: .after, length: 40) == NSRange(location: 30, length: 10))
        // And to an earlier one.
        #expect(View.rangePastText(from: NSRange(location: 30, length: 0), side: .before, length: 40) == NSRange(location: 0, length: 30))
        // A double click took a word: it stays whole either way.
        #expect(View.rangePastText(from: NSRange(location: 12, length: 5), side: .after, length: 40) == NSRange(location: 12, length: 28))
        #expect(View.rangePastText(from: NSRange(location: 12, length: 5), side: .before, length: 40) == NSRange(location: 0, length: 17))
        // A text that shrank under the drag.
        #expect(View.rangePastText(from: NSRange(location: 30, length: 4), side: .after, length: 20) == NSRange(location: 20, length: 0))
        #expect(View.rangePastText(from: NSRange(location: 30, length: 4), side: .before, length: 20) == NSRange(location: 0, length: 20))

        #expect(View.granularity(forClickCount: 1) == .selectByCharacter)
        #expect(View.granularity(forClickCount: 2) == .selectByWord)
        #expect(View.granularity(forClickCount: 3) == .selectByParagraph)
    }

    @Test("A covered text that loses its whole part still refreshes what the quote button holds")
    func shrinkingCoveredTextRefreshesTheSelection() async throws {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("A longer text that will shrink.", y: 60)
        let third = page.text("The last text.", y: 120)

        // A drag upward from the last text into the middle of the second.
        third.setSelectedRange(NSRange(location: 0, length: 8))
        page.selection.reach.extend(from: third, toWindowPoint: page.pointer(in: second, at: 19))
        page.selection.selectionChanged(in: third)
        #expect(second.reachRange == NSRange(location: 19, length: 12))
        #expect(first.reachRange == nil)
        #expect(page.selection.selectedText == "will shrink.\n\nThe last")

        // The second text is replaced by one that ends before its part began.
        second.setProse(Page.prose("A longer text."))
        #expect(second.reachRange == nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(page.selection.selectedText == "The last", "the quote button no longer holds the removed text")
    }

    // MARK: - What the texts show and what a copy writes

    @Test("A selection runs from one message into the next, over the grey line between them")
    func selectionRunsIntoTheNextMessage() throws {
        let page = Page()
        let first = page.text("First answer.\nSecond paragraph.", y: 0)
        // A grey line sits here: it is not a text, so nothing stands for it.
        let second = page.text("A message on the way.", y: 70)
        let third = page.text("The final answer here.", y: 120)

        // As AppKit leaves the text a drag began in: selected to its end.
        first.setSelectedRange(NSRange(location: 6, length: 25))
        page.selection.reach.extend(from: first, toWindowPoint: page.pointer(in: third, at: 9))

        #expect(second.reachRange == NSRange(location: 0, length: 21))
        #expect(third.reachRange == NSRange(location: 0, length: 9))
        #expect(first.reachRange == nil, "the text the drag began in keeps its own selection")
        #expect(second.selectedRange().length == 0, "the others show their part without taking the selection")
        #expect(page.selection.reach.extends(from: first))
        #expect(page.selection.reach.covers(second))

        let copied = "answer.\nSecond paragraph.\n\nA message on the way.\n\nThe final"
        #expect(first.selectedPlainText == copied)
        #expect(page.copy(from: first) == copied)
        page.selection.selectionChanged(in: first)
        #expect(page.selection.selectedText == copied, "the quote button quotes all of it")

        // Back up onto the grey line: the later texts are let go.
        page.selection.reach.extend(from: first, toWindowPoint: page.point(x: 80, y: 55))
        #expect(second.reachRange == nil)
        #expect(third.reachRange == nil)
        #expect(first.selectedPlainText == "answer.\nSecond paragraph.")
    }

    @Test("A pointer beside a line reaches that line's end, and one between characters the nearer side")
    func pointerPositionIsReadFromTheTextsOwnLayout() throws {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("alpha beta\ngamma", y: 60)
        first.setSelectedRange(NSRange(location: 6, length: 7))

        // Far to the right of the first line: up to its end, before the line break.
        let lineEnd = page.pointer(in: second, at: 9)
        page.selection.reach.extend(from: first, toWindowPoint: NSPoint(x: lineEnd.x + 250, y: lineEnd.y))
        #expect(second.reachRange == NSRange(location: 0, length: 10))
        #expect(page.copy(from: first) == "answer.\n\nalpha beta")

        // In the trailing half of a character the insertion point is after it.
        let leading = page.pointer(in: second, at: 2)
        let next = page.pointer(in: second, at: 3)
        let trailingHalf = NSPoint(x: leading.x + (next.x - leading.x) * 0.8, y: leading.y)
        page.selection.reach.extend(from: first, toWindowPoint: trailingHalf)
        #expect(second.reachRange == NSRange(location: 0, length: 3))

        // Below the last line, past its end: the whole text.
        let last = page.pointer(in: second, at: 15)
        page.selection.reach.extend(from: first, toWindowPoint: NSPoint(x: last.x + 250, y: last.y))
        #expect(second.reachRange == NSRange(location: 0, length: 16))
    }

    @Test("A pointer in the trailing half of an emoji takes the whole character, never half of its pair")
    func pointerNeverSplitsACharacter() throws {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("ab\u{1F6AB}cd", y: 60)
        first.setSelectedRange(NSRange(location: 6, length: 7))

        let leading = page.pointer(in: second, at: 2)
        let next = page.pointer(in: second, at: 4)
        #expect(next.x > leading.x)
        page.selection.reach.extend(from: first, toWindowPoint: NSPoint(x: leading.x + (next.x - leading.x) * 0.8, y: leading.y))
        #expect(second.reachRange == NSRange(location: 0, length: 4))
        #expect(page.copy(from: first) == "answer.\n\nab\u{1F6AB}")

        page.selection.reach.extend(from: first, toWindowPoint: NSPoint(x: leading.x + (next.x - leading.x) * 0.2, y: leading.y))
        #expect(second.reachRange == NSRange(location: 0, length: 2))
    }

    @Test("Select All in a text whose whole is already selected ends the parts in the other texts")
    func selectAllEndsTheCarriedParts() throws {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("Second answer.", y: 60)
        first.setSelectedRange(NSRange(location: 0, length: 13))
        page.selection.reach.extend(from: first, toWindowPoint: page.pointer(in: second, at: 6))
        page.selection.selectionChanged(in: first)
        #expect(second.reachRange == NSRange(location: 0, length: 6))
        #expect(page.selection.selectedText == "First answer.\n\nSecond")

        first.selectAll(nil)
        #expect(second.reachRange == nil)
        #expect(first.selectedRange() == NSRange(location: 0, length: 13))
        #expect(page.selection.selectedText == "First answer.")
        #expect(page.copy(from: first) == "First answer.")
    }

    @Test("In a row made tall by a wrapped cell, the pointer under a short cell's text still picks a place along it")
    func pointerUnderAShortCellPicksAPlaceAlongIt() throws {
        let page = Page()
        let table = UUID()
        let above = page.text("First answer.", y: 0)
        let key = page.text("STAR-12262", x: 0, y: 100, width: 80, cell: .init(table: table, row: 0, column: 0))
        // Two lines: the row is as tall as this cell.
        let summary = page.text("alpha beta gamma delta", x: 120, y: 100, width: 90, cell: .init(table: table, row: 0, column: 1))
        #expect(summary.frame.height > key.frame.height * 1.5)
        above.setSelectedRange(NSRange(location: 6, length: 7))

        // Level with the summary's second line, under the key's fifth character.
        let alongKey = page.pointer(in: key, at: 5)
        let underKey = NSPoint(x: alongKey.x, y: page.point(x: 0, y: summary.frame.maxY - 4).y)
        page.selection.reach.extend(from: above, toWindowPoint: underKey)
        #expect(key.reachRange == NSRange(location: 0, length: 5))
        #expect(summary.reachRange == nil)
        #expect(page.copy(from: above) == "answer.\n\nSTAR-")
    }

    @Test("In a window that is not key the carried-on selection is grey, as the text view's own is")
    func reachFillFollowsTheWindowsKeyState() {
        #expect(MarkdownProseTextView.reachFillColor(isKeyWindow: true) == Stanford.textSelectionNSColor)
        #expect(MarkdownProseTextView.reachFillColor(isKeyWindow: false) == NSColor.unemphasizedSelectedTextBackgroundColor)
    }

    @Test("A drag upward joins the texts in reading order")
    func upwardSelectionIsCopiedInReadingOrder() {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("A message on the way.", y: 70)
        let third = page.text("The final answer here.", y: 120)

        third.setSelectedRange(NSRange(location: 0, length: 9))
        page.selection.reach.extend(from: third, toWindowPoint: page.pointer(in: first, at: 6))

        #expect(first.reachRange == NSRange(location: 6, length: 7))
        #expect(second.reachRange == NSRange(location: 0, length: 21))
        #expect(third.selectedPlainText == "answer.\n\nA message on the way.\n\nThe final")
    }

    @Test("A double click's drag takes whole words in the other texts too")
    func wordsStayWholeAcrossTexts() {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("A message on the way.", y: 70)

        first.setSelectedRange(NSRange(location: 6, length: 7))
        page.selection.reach.extend(
            from: first,
            toWindowPoint: page.pointer(in: second, at: 4),
            granularity: .selectByWord
        )

        #expect(second.reachPlainText == "A message")
    }

    @Test("A selection through a table copies its rows as tab-separated cells")
    func selectionThroughATableCopiesRows() {
        let page = Page()
        let table = UUID()
        let above = page.text("Visits by site:", y: 0)
        var cells: [[MarkdownProseTextView]] = []
        for (row, words) in [["Site", "Visits", "Note"], ["North\nclinic", "1,204", ""], ["South", "88", "ok"]].enumerated() {
            cells.append(words.enumerated().map { column, word in
                page.text(
                    word, x: CGFloat(column) * 120, y: 60 + CGFloat(row) * 60, width: 100,
                    cell: Span.Cell(table: table, row: row, column: column)
                )
            })
        }
        let below = page.text("One site is missing.", y: 260)

        above.setSelectedRange(NSRange(location: 0, length: 15))
        page.selection.reach.extend(from: above, toWindowPoint: page.pointer(in: below, at: 8))

        #expect(above.selectedPlainText == """
        Visits by site:

        Site\tVisits\tNote
        North clinic\t1,204\t
        South\t88\tok

        One site
        """, "a cell's own line break would shift the columns; an empty cell keeps its place")

        // Begun in a cell, ended in a cell of the next row.
        let from = cells[1][1]
        from.setSelectedRange(NSRange(location: 0, length: 5))
        page.selection.reach.extend(from: from, toWindowPoint: page.pointer(in: cells[2][1], at: 1))
        #expect(cells[1][0].reachRange == nil, "a new selection lets go of the old one's parts")
        #expect(below.reachRange == nil)
        #expect(from.selectedPlainText == "1,204\t\nSouth\t8")
    }

    @Test("The parts in other texts go when the selection is changed some other way, or its text leaves")
    func otherPartsFollowTheSelection() {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("A message on the way.", y: 70)
        let third = page.text("The final answer here.", y: 120)
        func drag() {
            first.setSelectedRange(NSRange(location: 6, length: 7))
            page.selection.reach.extend(from: first, toWindowPoint: page.pointer(in: third, at: 9))
        }

        // The keyboard, or Select All, moves the selection of the text it began in.
        drag()
        first.setSelectedRange(NSRange(location: 0, length: 5))
        #expect(second.reachRange == nil)
        #expect(third.reachRange == nil)
        #expect(page.selection.selectedText == "First")

        // A covered text leaves the conversation: the rest stays selected.
        drag()
        page.selection.viewRemoved(second)
        #expect(second.reachRange == nil)
        #expect(page.selection.selectedText == "answer.\n\nThe final")

        // The text the drag began in gives up the keyboard.
        drag()
        #expect(page.window.makeFirstResponder(first))
        #expect(page.window.makeFirstResponder(nil))
        #expect(third.reachRange == nil)
        #expect(!page.selection.hasSelection)

        // The text it began in leaves.
        drag()
        page.selection.viewRemoved(first)
        #expect(third.reachRange == nil)
        #expect(!page.selection.hasSelection)
    }

    @Test("A covered text that grows keeps its part; one that shrinks keeps what is left of it")
    func coveredTextThatChangesKeepsItsPart() {
        let page = Page()
        let first = page.text("First answer.", y: 0)
        let second = page.text("A message on the way.", y: 70)
        first.setSelectedRange(NSRange(location: 6, length: 7))
        page.selection.reach.extend(from: first, toWindowPoint: page.point(x: 80, y: 300))
        #expect(second.reachRange == NSRange(location: 0, length: 21))

        second.setProse(Page.prose("A message on the way, and more."))
        #expect(second.reachRange == NSRange(location: 0, length: 21))

        second.setProse(Page.prose("A message"))
        #expect(second.reachRange == NSRange(location: 0, length: 9))
        #expect(first.selectedPlainText == "answer.\n\nA message")
    }

    @Test("A text outside a conversation selects as it always did")
    func textOutsideAConversationIsUnchanged() {
        let view = MarkdownProseTextView.make()
        view.setProse(Page.prose("A document's paragraph."))

        view.setSelectedRange(NSRange(location: 2, length: 8))

        #expect(view.selectedPlainText == "document")
        #expect(view.reachRange == nil)
    }

    // MARK: - An answer's code and tables

    @Test("An answer's code block and table cells are texts a selection can run through")
    func codeAndCellsAreTexts() throws {
        let answer = """
        The counts:

        | Site | Visits |
        | --- | ---: |
        | **North** | 1,204 |
        | South | 88 |

        ```sql
        select site, count(*)
        from visits
        ```

        One site is missing.
        """
        let host = NSHostingView(rootView: MarkdownTextView(text: answer).frame(width: 640))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 600)
        host.layoutSubtreeIfNeeded()

        let views = Self.proseViews(in: host)
        let cells = views.filter { $0.selectionCell != nil }
            .sorted { ($0.selectionCell?.row ?? 0, $0.selectionCell?.column ?? 0) < ($1.selectionCell?.row ?? 0, $1.selectionCell?.column ?? 0) }
        #expect(cells.map(\.string) == ["Site", "Visits", "North", "1,204", "South", "88"])
        #expect(Set(cells.compactMap(\.selectionCell?.table)).count == 1)
        #expect(cells.allSatisfy { $0.frame.width > 0 && $0.frame.height > 0 })
        let bold = cells[2].textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(bold?.fontDescriptor.symbolicTraits.contains(.bold) == true, "a cell keeps its inline marks")
        #expect(cells[3].textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
            .flatMap { ($0 as? NSParagraphStyle)?.alignment } == .right)

        // A cell's own menu still copies the whole table.
        #expect(cells[0].copyOffers.map(\.title) == ["Copy Table", "Copy Table as Markdown"])
        #expect(cells[0].copyOffers.first?.text() == "Site\tVisits\nNorth\t1,204\nSouth\t88")

        let others = views.filter { $0.selectionCell == nil }.map(\.string)
        #expect(others.contains { $0.hasPrefix("select site, count(*)\nfrom visits") }, "the code is one text")
        #expect(others.contains("The counts:"))
        #expect(others.contains("One site is missing."))
    }

    @Test("A code block and a table keep their place's identity as a live answer grows")
    func codeAndTablesKeepTheirIdentity() {
        func placed(_ text: String) -> [String] {
            MarkdownTextView.makeSegments(blocks: MarkdownTextView.parse(text), prose: .chat, carriesControls: { _ in false })
                .map(\.id)
                .filter { $0.hasPrefix("prose-") || $0.hasPrefix("code-") || $0.hasPrefix("table-") }
        }
        let start = "Intro.\n\n```\none\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |"

        let before = placed(start)
        let after = placed(start + "\n| 3 | 4 |\n\nMore.")

        #expect(before.count == 3)
        #expect(before.contains { $0.hasPrefix("code-") } && before.contains { $0.hasPrefix("table-") })
        #expect(Array(after.prefix(3)) == before, "the same views are kept, so their text views are too")
    }

    @Test("A list item that carries suggestion controls is a text like the items around it")
    func itemsWithControlsAreTexts() {
        let answer = "Done.\n\n## Next steps\n\n- Run the export again\n- Check the totals"
        let host = NSHostingView(
            rootView: MarkdownTextView(text: answer, onSuggestedNextStep: { _ in }).frame(width: 640)
        )
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        host.layoutSubtreeIfNeeded()

        let texts = Self.proseViews(in: host).map(\.string)

        #expect(texts.contains { $0.contains("Run the export again") })
        #expect(texts.contains { $0.contains("Check the totals") })
    }

    @Test("Text that is not selectable, and a very large table, keep their plain cells")
    func plainCellsStayPlain() {
        let small = "| A | B |\n| --- | --- |\n| 1 | 2 |"
        let plain = NSHostingView(rootView: MarkdownTextView(text: small, isSelectable: false).frame(width: 640))
        plain.layoutSubtreeIfNeeded()
        #expect(Self.proseViews(in: plain).isEmpty)

        let rows = MarkdownTextView.selectableTableCellLimit / 2 + 1
        let large = "| A | B |\n| --- | --- |\n" + (0..<rows).map { "| \($0) | x |" }.joined(separator: "\n")
        let host = NSHostingView(rootView: MarkdownTextView(text: large).frame(width: 640))
        host.layoutSubtreeIfNeeded()
        #expect(Self.proseViews(in: host).isEmpty, "over the limit: no text view per cell")
    }

    @Test("A selectable table and code block take the room the plain ones took")
    func selectableBlocksMeasureLikeThePlainOnes() {
        StanfordFontRegistrar.registerBundledFonts()
        let source = """
        | Site | Visits | Status |
        | --- | ---: | --- |
        | North clinic | 1,204 | done |
        | South | 88 | in progress |
        | A longer site name that wraps onto a second line of its cell | 3 | waiting |

        ```
        first line
        second line
        third line
        ```
        """

        let selectable = Self.fittingHeight(MarkdownTextView(text: source, isSelectable: true))
        let plain = Self.fittingHeight(MarkdownTextView(text: source, isSelectable: false))

        // As for prose: exact with the bundled faces, a point a line apart
        // with the system face a machine without them falls back to.
        #expect(abs(selectable - plain) <= 10, "selectable \(selectable), plain \(plain)")
    }

    // MARK: - Helpers

    private static func fittingHeight(_ view: MarkdownTextView) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: 640))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private static func proseViews(in view: NSView) -> [MarkdownProseTextView] {
        (view as? MarkdownProseTextView).map { [$0] } ?? view.subviews.flatMap(proseViews(in:))
    }
}

/// A conversation's texts laid out in a window that is never shown.
@MainActor
private final class Page {
    final class Flipped: NSView {
        override var isFlipped: Bool { true }
    }

    let selection = ConversationSelection()
    let window = NSWindow(
        contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 600),
        styleMask: [.borderless], backing: .buffered, defer: true
    )
    private let content = Flipped(frame: NSRect(x: 0, y: 0, width: 600, height: 600))

    init() {
        window.isReleasedWhenClosed = false
        window.contentView = content
    }

    static func prose(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])
    }

    /// A text of the conversation, its top at `y`, as tall as its lines.
    func text(
        _ string: String,
        x: CGFloat = 0,
        y: CGFloat,
        width: CGFloat = 400,
        cell: ConversationSelectionSpan.Cell? = nil
    ) -> MarkdownProseTextView {
        let view = MarkdownProseTextView.make()
        view.selectionObserver = selection
        view.selectionCell = cell
        view.setProse(Self.prose(string))
        view.frame = NSRect(x: x, y: y, width: width, height: max(view.proseSize(forWidth: width).height, 1))
        content.addSubview(view)
        return view
    }

    /// A point of the page as the window has it.
    func point(x: CGFloat, y: CGFloat) -> NSPoint {
        content.convert(NSPoint(x: x, y: y), to: nil)
    }

    /// The point just inside the leading edge of a character.
    func pointer(in view: MarkdownProseTextView, at character: Int) -> NSPoint {
        guard let layoutManager = view.layoutManager, let container = view.textContainer else { return .zero }
        let glyph = layoutManager.glyphIndexForCharacter(at: character)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        return view.convert(NSPoint(x: rect.minX + 0.5, y: rect.midY), to: nil)
    }

    func copy(from view: MarkdownProseTextView) -> String? {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("astra.tests.selection.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        return view.writeSelection(to: pasteboard, type: .string) ? pasteboard.string(forType: .string) : nil
    }
}
